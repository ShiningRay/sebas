# spec-external-ok: 本机临时目录 Gateway/配置热更新/假 provider，无外部网络
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../../src/sebas"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"

private def notices_gw_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-gateway-notices-admin", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def notices_gw_yaml(max_body_bytes : Int32 = 512, enabled : String = "true") : String
  <<-YAML
    notices:
      enabled: #{enabled}
      health_window_ms: 30000
      source_cooldown_ms: 60000
      max_targets: 10
      max_body_bytes: #{max_body_bytes}
    agents:
      main:
        model: fake/chat
      work:
        model: fake/chat
    gateway:
      ipc: { port: 0 }
      http: { port: 0 }
    YAML
end

module Sebas
  describe "Gateway notices 管理面注入与配置热更新（M12.6-WP3 #1067 E8/E9/E10）" do
    it "Gateway 注入 NoticesService；广播经 admit_notice 入链路；热更新后下一次发射用新上限；invalid 保旧" do
      dir = notices_gw_dir("reload")
      config_path = dir / "config.yaml"
      initial = notices_gw_yaml(512)
      File.write(config_path, initial)
      config = Platform::Config::Loader.from_content(initial)
      gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ack"]).as(Providers::Provider)
      end
      begin
        commands = gateway.ipc.commands
        commands.notices_service.should_not be_nil

        too_big = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("x" * 600),
        }).should_not be_nil
        too_big.status.should eq(400)
        too_big.error.to_s.should contain("max_body_bytes")
        gateway.store.broadcast_count.should eq(0_i64)

        updated = initial.sub("max_body_bytes: 512", "max_body_bytes: 1024")
          .sub("enabled: true", "enabled: false")
        manager = gateway.reload_manager
        manager.should_not be_nil
        if reloader = manager
          reload = reloader.reload_from_content(updated)
          reload.accepted.should be_true
        end
        gateway.config.notices.max_body_bytes.should eq(1024)
        gateway.config.notices.enabled?.should be_false

        accepted = commands.call("notices.broadcast", {
          "body"         => JSON::Any.new("x" * 600),
          "title"        => JSON::Any.new("热更新后广播"),
          "broadcast_id" => JSON::Any.new("bcast:gw:1"),
        }).should_not be_nil
        accepted.status.should eq(200)
        receipt = accepted.payload || raise "missing gateway receipt"
        receipt["broadcast_id"].as_s.should eq("bcast:gw:1")
        receipt["total"].as_i.should eq(2)
        receipt["accepted"].as_i.should eq(2)
        receipt["duplicate"].as_i.should eq(0)
        gateway.store.broadcast("bcast:gw:1").body.bytesize.should eq(600)
        gateway.store.deliveries("bcast:gw:1").map(&.status).should eq(["accepted", "accepted"])

        listed = commands.call("notices.list", {} of String => JSON::Any).should_not be_nil
        listed.status.should eq(200)
        summaries = (listed.payload || raise "missing list").["broadcasts"].as_a
        summaries.size.should eq(1)
        summaries[0]["broadcast_id"].as_s.should eq("bcast:gw:1")
        summaries[0]["total"].as_i.should eq(2)
        summaries[0]["accepted"].as_i.should eq(2)

        detail = commands.call("notices.list", {
          "broadcast_id" => JSON::Any.new("bcast:gw:1"),
        }).should_not be_nil
        detail.status.should eq(200)
        detail_payload = detail.payload || raise "missing detail"
        detail_payload["body"].as_s.bytesize.should eq(600)
        detail_payload["deliveries"].as_a.map(&.["agent_id"].as_s).should eq(["main", "work"])

        # invalid 候选整体拒绝：未知键/越界均保旧（max_body_bytes 仍是 1024）。
        if reloader = gateway.reload_manager
          bad_range = reloader.reload_from_content(updated.sub("max_body_bytes: 1024", "max_body_bytes: 255"))
          bad_range.accepted.should be_false
          bad_range.errors.join("\n").should contain("notices.max_body_bytes must be in 256..16384")
          bad_key = reloader.reload_from_content(updated.sub("max_targets: 10", "mystery: 1"))
          bad_key.accepted.should be_false
          bad_key.errors.join("\n").should contain("notices.mystery unknown key")
        end
        gateway.config.notices.max_body_bytes.should eq(1024)
        gateway.config.notices.enabled?.should be_false

        # 旧上限 1024 仍生效：1200 字节被 400 拒绝、不新增广播。
        over_old = commands.call("notices.broadcast", {
          "body" => JSON::Any.new("y" * 1200),
        }).should_not be_nil
        over_old.status.should eq(400)
        gateway.store.broadcast_count.should eq(1_i64)

        # 热更新成功换成 2048：下一发射接受 1200 字节；enabled=false 仅控自动源，命令仍可用。
        next_yaml = updated.sub("max_body_bytes: 1024", "max_body_bytes: 2048")
        if reloader = gateway.reload_manager
          reloader.reload_from_content(next_yaml).accepted.should be_true
        end
        gateway.config.notices.max_body_bytes.should eq(2048)
        accepted2 = commands.call("notices.broadcast", {
          "body"         => JSON::Any.new("y" * 1200),
          "broadcast_id" => JSON::Any.new("bcast:gw:2"),
        }).should_not be_nil
        accepted2.status.should eq(200)
        gateway.store.broadcast("bcast:gw:2").body.bytesize.should eq(1200)

        if reloader = gateway.reload_manager
          narrow_yaml = next_yaml.sub("max_targets: 10", "max_targets: 1")
          reloader.reload_from_content(narrow_yaml).accepted.should be_true
        end
        gateway.config.notices.max_targets.should eq(1)
        over_targets = commands.call("notices.broadcast", {
          "body"         => JSON::Any.new("target limit"),
          "broadcast_id" => JSON::Any.new("bcast:gw:3"),
        }).should_not be_nil
        over_targets.status.should eq(400)
        over_targets.error.to_s.should contain("max_targets")
        gateway.store.broadcast_count.should eq(2_i64)
      ensure
        gateway.shutdown
        FileUtils.rm_rf(dir)
      end
    end
  end
end
