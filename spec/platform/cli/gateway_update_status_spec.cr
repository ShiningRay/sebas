require "spec"
require "json"
require "file_utils"
require "http/client"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/update/state_store"
require "../../../src/admin/service/update_view"
require "../../../src/admin/tui/client"
require "../../support/gateway_spec_helper"

WP4G_STORE = ::Sebas::Platform::Update::StateStore

def wp4g_config : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
    gateway:
      http: { port: 0, token: "wp4-token" }
      ipc: { port: 0 }
    update:
      drain_timeout_seconds: 5
      auto_check: false
    agents:
      main: { model: fake/chat }
    YAML
end

def wp4g_gateway(config : ::Sebas::Platform::Config::Config, data_dir : Path,
                 managed_root : Path?) : ::Sebas::Platform::CLI::Gateway
  gateway = ::Sebas::Platform::CLI::Gateway.new(config, data_dir) do |agent, _key|
    ::Sebas::Providers::FakeProvider.new(agent.model, [] of String).as(::Sebas::Providers::Provider)
  end
  gateway.managed_root = managed_root
  gateway.wire_update_gate!
  gateway
end

def wp4g_root_provider(root : Path?) : Path?
  root
end

def wp4g_root : Path
  root = Path[Dir.tempdir, "sebas-wp4-status", Random::Secure.hex(6)]
  FileUtils.mkdir_p(root / "updates")
  WP4G_STORE.write_current(root, ::Sebas::Platform::Update::StateStore::CurrentState.new(
    schema_version: 1, install_id: "11111111-1111-4111-8111-111111111111", version: "0.10.0",
    platform: "linux_x86_64", asset_sha256: "a" * 64, db_target_schema: 26,
    confirmed_at: "2027-01-02T00:00:00Z"))
  WP4G_STORE.write_pending(root, ::Sebas::Platform::Update::StateStore::PendingState.new(
    schema_version: 1, attempt_id: "att-1", target_version: "0.11.0", target_platform: "linux_x86_64",
    manifest_sha256: "m" * 64, asset_sha256: "b" * 64, db_target_schema: 26,
    db_rollback_ok_to: [] of Int32, phase: "staged", attempts: 0, max_attempts: 2,
    error: nil, updated_at: "2027-01-02T00:00:00Z"))
  WP4G_STORE.write_last_check(root, ::Sebas::Platform::Update::StateStore::LastCheck.new(
    1, "2027-01-02T01:00:00Z", "0.10.0", "0.11.0", "stable", true))
  root
end

module Sebas
  module Platform
    module CLI
      describe "update.status shared service and transports (M13-WP4 #1144, §9 / E15)" do
        it "Commands#update_status: 501 unwired, 503 no root, 200 projection, 503 corrupt" do
          dir = gateway_tmp_dir("wp4g-cmds")
          store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
          root = wp4g_root
          begin
            commands = ::Sebas::Admin::Service::Commands.new(store, dir)
            commands.update_status({} of String => JSON::Any).status.should eq(501)
            commands.update_view = ::Sebas::Admin::Service::UpdateView.new(-> { nil.as(Path?) })
            commands.update_status({} of String => JSON::Any).status.should eq(503)
            commands.update_view = ::Sebas::Admin::Service::UpdateView.new(-> { root.as(Path?) })
            result = commands.update_status({} of String => JSON::Any)
            result.status.should eq(200)
            payload = result.payload.should_not be_nil
            payload["current"]["version"].as_s.should eq("0.10.0")
            payload["pending"]["phase"].as_s.should eq("staged")
            payload["last_check"]["latest_version"].as_s.should eq("0.11.0")

            File.write(root / "updates" / "current.json", "{bad json")
            corrupt = commands.update_status({} of String => JSON::Any)
            corrupt.status.should eq(503)
            corrupt.code.should eq("state_corrupt")
          ensure
            store.close
            FileUtils.rm_rf(dir)
            FileUtils.rm_rf(root)
          end
        end

        it "IPC and HTTP expose the same authenticated update.status payload; unauthenticated rejected" do
          data_dir = gateway_tmp_dir("wp4g-status")
          root = wp4g_root
          gateway = wp4g_gateway(wp4g_config, data_dir, root)
          begin
            gateway.update_updater.should_not be_nil
            gateway.update_idle?.should be_true
            gateway.update_turn_started
            gateway.update_idle?.should be_false
            gateway.update_turn_finished
            gateway.ipc.listen
            gateway.http.listen

            ipc_payload = begin
              client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
              begin
                client.handshake.should_not be_nil
                resp = client.request("update.status", {} of String => JSON::Any, "s1").should_not be_nil
                resp["ok"]?.try(&.as_bool?).should be_true
                payload = resp["payload"].as_h
                payload["current"]["version"].as_s.should eq("0.10.0")
                payload["pending"]["phase"].as_s.should eq("staged")
                payload["last_check"]["latest_version"].as_s.should eq("0.11.0")
                payload
              ensure
                client.close
              end
            end

            bad = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path, token: "wrong")
            begin
              bad.handshake.should_not be_nil
              refused = bad.request("update.status", {} of String => JSON::Any, "s2").should_not be_nil
              refused["ok"]?.try(&.as_bool?).should be_false
              (refused["code"]?.try(&.as_s?) || refused["error"]?.try(&.as_s?).to_s).should contain("unauthorized")
            ensure
              bad.close
            end

            url = "http://127.0.0.1:#{gateway.http.port}/api/v1/update.status"
            HTTP::Client.get(url).status_code.should eq(401)
            headers = HTTP::Headers{"Authorization" => "Bearer wp4-token"}
            ok_resp = HTTP::Client.get(url, headers: headers)
            ok_resp.status_code.should eq(200)
            http_payload = JSON.parse(ok_resp.body).as_h
            http_payload.should eq(ipc_payload)

            post = HTTP::Client.post(url, headers: headers, body: "{}")
            post.status_code.should_not eq(200)
          ensure
            gateway.shutdown
            FileUtils.rm_rf(data_dir)
            FileUtils.rm_rf(root)
          end
        end

        it "update capability is not registered as an Agent tool or slash command" do
          ::Sebas::Platform::CLI::CommandRegistry.all.none?(&.name.starts_with?("update")).should be_true
          registry = ::Sebas::Tools.default_registry(::Sebas::Channels::Registry.new)
          registry.names.none?(&.starts_with?("update")).should be_true
        end
      end
    end
  end
end
