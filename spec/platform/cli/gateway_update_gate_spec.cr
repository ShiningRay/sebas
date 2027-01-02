require "spec"
require "json"
require "file_utils"
require "http/client"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/update/supervisor_state"
require "../../../src/platform/update/supervisor_contract"
require "../../../src/platform/update/state_store"
require "../../../src/admin/tui/client"
require "../../support/gateway_spec_helper"

WP3G_STORE = ::Sebas::Platform::Update::StateStore
WP3G_STATE = ::Sebas::Platform::Update::SupervisorState
WP3G_ERR   = ::Sebas::Platform::Update::UpdateError

def wp3g_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
    gateway:
      http: { port: 0, token: "wp3g-token" }
      ipc: { port: 0 }
    update:
      drain_timeout_seconds: 5
    agents:
      main: { model: fake/chat }
    YAML
end

def wp3g_gateway(config : ::Sebas::Platform::Config::Config, data_dir : Path,
                 managed_root : Path?) : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, [] of String).as(::Sebas::Providers::Provider)
  end
  gateway.managed_root = managed_root
  gateway.wire_update_gate!
  gateway
end

def wp3g_root(current_version : String = "0.9.0") : Path
  root = Path[Dir.tempdir, "sebas-wp3-gateway", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  WP3G_STORE.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: current_version,
    platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
    confirmed_at: "2027-01-02T00:00:00Z"))
  root
end

def wp3g_pending(root : Path, target : String, phase : String = "restarting",
                 attempts : Int32 = 1, db_target_schema : Int32 = 0) : Nil
  WP3G_STORE.write_pending(root, ::Sebas::Platform::Update::StateStore::PendingState.new(
    schema_version: 1, attempt_id: "att-1", target_version: target, target_platform: "linux_x86_64",
    manifest_sha256: "m" * 64, asset_sha256: "b" * 64, db_target_schema: db_target_schema,
    db_rollback_ok_to: [] of Int32, phase: phase, attempts: attempts,
    max_attempts: 2, error: nil, updated_at: "2027-01-02T00:00:00Z"))
end

def wp3g_with_env(key : String, value : String?, &)
  old = ENV[key]?
  if value
    ENV[key] = value
  else
    ENV.delete(key)
  end
  begin
    yield
  ensure
    if old
      ENV[key] = old
    else
      ENV.delete(key)
    end
  end
end

module Sebas
  module Platform
    module CLI
      describe "gateway update gate & drain (M13-WP3 #1143, E8–E10)" do
        it "E10: ready gate commits current, clears pending and opens admission only after checks pass" do
          data_dir = gateway_tmp_dir("wp3g-ready")
          root = wp3g_root("0.9.0")
          schema = ::Sebas::Platform::Store::MIGRATIONS.last.version
          wp3g_pending(root, target: ::Sebas::VERSION, phase: "restarting", attempts: 1,
            db_target_schema: schema)
          gateway = wp3g_gateway(wp3g_config, data_dir, root)
          begin
            gateway.run
            WP3G_STORE.read_pending(root).should be_nil
            current = WP3G_STORE.read_current(root).should_not be_nil
            current.version.should eq(::Sebas::VERSION)
            current.asset_sha256.should eq("b" * 64)
            current.db_target_schema.should eq(schema)
            gateway.admission_open?.should be_true
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end

        it "E10: ready failure (schema mismatch) keeps pending/current unchanged and leaves admission closed" do
          data_dir = gateway_tmp_dir("wp3g-fail")
          root = wp3g_root("0.9.0")
          wp3g_pending(root, target: ::Sebas::VERSION, phase: "restarting", attempts: 1,
            db_target_schema: 9999)
          gateway = wp3g_gateway(wp3g_config, data_dir, root)
          begin
            expect_raises(WP3G_ERR, "state_corrupt") { gateway.run }
            gateway.admission_open?.should be_false
            pending = WP3G_STORE.read_pending(root).should_not be_nil
            pending.phase.should eq("verifying")
            (WP3G_STORE.read_current(root).should_not be_nil).version.should eq("0.9.0")
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end

        it "E10: admitted inbound hook is rejected with 503 before ready and accepted path resumes after commit" do
          data_dir = gateway_tmp_dir("wp3g-gate")
          root = wp3g_root("0.9.0")
          schema = ::Sebas::Platform::Store::MIGRATIONS.last.version
          wp3g_pending(root, target: ::Sebas::VERSION, phase: "restarting", attempts: 1,
            db_target_schema: schema)
          gateway = wp3g_gateway(wp3g_config, data_dir, root)
          begin
            gateway.update_ready_prepare!
            gateway.admission_open?.should be_false
            (WP3G_STORE.read_pending(root).should_not be_nil).phase.should eq("verifying")
            gateway.ipc.listen
            gateway.http.listen
            headers = HTTP::Headers{"Authorization" => "Bearer wp3g-token"}
            blocked = HTTP::Client.post("http://127.0.0.1:#{gateway.http.port}/hooks/test",
              headers: headers, body: "{}")
            blocked.status_code.should eq(503)

            gateway.update_ready_complete!
            gateway.admission_open?.should be_true
            WP3G_STORE.read_pending(root).should be_nil
            (WP3G_STORE.read_current(root).should_not be_nil).version.should eq(::Sebas::VERSION)
            after = HTTP::Client.post("http://127.0.0.1:#{gateway.http.port}/hooks/test",
              headers: headers, body: "{}")
            after.status_code.should eq(404)
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end

        it "E8/E9: drain requires supervision + staged pending + auth; drains and emits exit 75" do
          data_dir = gateway_tmp_dir("wp3g-drain")
          root = wp3g_root("0.9.0")
          wp3g_pending(root, target: "99.0.0", phase: "staged", attempts: 0)
          gateway = wp3g_gateway(wp3g_config, data_dir, root)
          begin
            codes = [] of Int32
            gateway.update_exit_handler = ->(code : Int32) { codes << code; nil }
            gateway.ipc.listen

            # 未认证：拒绝（认证闸在 IPC 层）
            unauth = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path, token: "wrong")
            begin
              unauth.handshake.should_not be_nil
              refused = unauth.request("update.drain_for_update", {} of String => JSON::Any, "d0").should_not be_nil
              refused.should_not be_nil
              refused["ok"]?.try(&.as_bool?).should be_false
              (refused["code"]?.try(&.as_s?) || refused["error"]?.try(&.as_s?).to_s)
                .should contain("unauthorized")
            ensure
              unauth.close
            end

            # 未受监督：not_supervised
            client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
            begin
              client.handshake.should_not be_nil
              wp3g_with_env("SEBAS_SUPERVISED", nil) do
                resp = client.request("update.drain_for_update", {} of String => JSON::Any, "d1").should_not be_nil
                resp["ok"]?.try(&.as_bool?).should be_false
                resp["code"]?.try(&.as_s?).should eq("not_supervised")
              end

              # 受监督：受理排空，置 draining、关准入闸，并发出 75
              wp3g_with_env("SEBAS_SUPERVISED", "1") do
                resp = client.request("update.drain_for_update", {} of String => JSON::Any, "d2").should_not be_nil
                resp["ok"]?.try(&.as_bool?).should be_true
                payload = resp["payload"].as_h
                payload["status"].as_s.should eq("draining")
                payload["drained"].as_bool.should be_true
                payload["target_version"].as_s.should eq("99.0.0")
                gateway.admission_open?.should be_false
                (WP3G_STORE.read_pending(root).should_not be_nil).phase.should eq("draining")
                wait_for(2.seconds) { codes == [75] }.should be_true
              end
            ensure
              client.close
            end
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end

        it "E9: drain without staged pending returns no_staged_update; in-flight turn delays drain until finished" do
          data_dir = gateway_tmp_dir("wp3g-wait")
          root = wp3g_root("0.9.0")
          gateway = wp3g_gateway(wp3g_config, data_dir, root)
          begin
            codes = [] of Int32
            gateway.update_exit_handler = ->(code : Int32) { codes << code; nil }
            gateway.ipc.listen
            client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
            begin
              client.handshake.should_not be_nil
              wp3g_with_env("SEBAS_SUPERVISED", "1") do
                missing = client.request("update.drain_for_update", {} of String => JSON::Any, "d0").should_not be_nil
                missing["ok"]?.try(&.as_bool?).should be_false
                missing["code"]?.try(&.as_s?).should eq("no_staged_update")

                wp3g_pending(root, target: "99.0.0", phase: "staged", attempts: 0)
                gateway.update_turn_started # 模拟在途 turn
                result = Channel(Hash(String, JSON::Any)?).new(1)
                spawn do
                  result.send(client.request("update.drain_for_update", {} of String => JSON::Any, "d1"))
                end
                sleep 120.milliseconds
                codes.should be_empty
                gateway.update_turn_finished
                resp = result.receive.should_not be_nil
                resp["ok"]?.try(&.as_bool?).should be_true
                resp["payload"]["drained"].as_bool.should be_true
                wait_for(2.seconds) { codes == [75] }.should be_true
                (WP3G_STORE.read_pending(root).should_not be_nil).phase.should eq("draining")
              end
            ensure
              client.close
            end
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end
      end
    end
  end
end
