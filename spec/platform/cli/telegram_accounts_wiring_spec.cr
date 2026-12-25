require "spec"
require "json"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"
require "../../support/fake_bot_api_server"

# Telegram 账号启停生产接线回归：启动装配与热更新都必须尊重 enabled?
# 与 credentials_complete?，热更停用/启用真正停起 long-poll fiber（不是只改
# health 标签）。轮询只连本机 FakeBotApiServer（127.0.0.1 回环），零外网请求。
private def tg_wire_acc(id : String, bot_url : String, enabled : Bool = true,
                        token : String? = "123:testtoken") : String
  lines = ["      - id: #{id}"]
  if tok = token
    lines << "        bot_token: \"#{tok}\""
  end
  lines << "        api_base_url: #{bot_url}" unless bot_url.empty?
  lines << "        enabled: #{enabled}"
  lines << "        allow_missing_credentials: true" if token.nil?
  lines.join("\n")
end

private def tg_wire_yaml(accounts : Array(String), model : String = "fake/chat") : String
  ([
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "channels:",
    "  telegram:",
    "    accounts:",
  ] + accounts + [
    "agents:",
    "  main: { model: #{model} }",
  ]).join("\n") + "\n"
end

private def tg_wire_config(yaml : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

private def tg_wire_gateway(cfg : ::Sebas::Platform::Config::Config, dir : Path,
                            path : String) : ::Sebas::Platform::CLI::Gateway
  ::Sebas::Platform::CLI::Gateway.new(cfg, dir, path) do |_agent, _key|
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
end

private def tg_wire_rows(gateway : ::Sebas::Platform::CLI::Gateway) : Array(::JSON::Any)
  result = gateway.ipc.commands.call("accounts.list", {} of String => ::JSON::Any)
  raise "accounts.list failed: #{result.try(&.status)}" if result.nil? || result.status != 200
  payload = result.payload || raise "accounts.list no payload"
  payload["accounts"].as_a.select { |row| row["channel"].as_s == "telegram" }
end

private def tg_wire_row(gateway : ::Sebas::Platform::CLI::Gateway, account_id : String) : ::JSON::Any?
  tg_wire_rows(gateway).find { |row| row["account_id"].as_s == account_id }
end

describe "telegram account enabled wiring" do
  it "boot 时 enabled: false 的账号不注册到 Registry/Supervisor 也不发 getUpdates" do
    server = FakeBotApiServer.new
    server.delay_get_updates(60.milliseconds)
    server.serve
    dir = gateway_tmp_dir("tg-boot-disabled")
    url = "http://127.0.0.1:#{server.port}"
    yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: false)])
    config_path = dir / "config.yaml"
    File.write(config_path, yaml)
    gateway = tg_wire_gateway(tg_wire_config(yaml), dir, config_path.to_s)
    begin
      gateway.supervisor.start_all
      sleep 250.milliseconds
      gateway.channels.find("telegram", "tg-main").should be_nil
      gateway.supervisor.adapters.select { |a| a.channel_type == "telegram" }.should be_empty
      server.recorded_offsets.should be_empty
      row = tg_wire_row(gateway, "tg-main").should_not be_nil
      row["health"].as_s.should eq("disabled")
      row["bound"].as_bool.should be_false
    ensure
      gateway.shutdown
      server.close
      FileUtils.rm_rf(dir)
    end
  end

  it "热更新 enabled 变更真正停起轮询；配置未变时在册适配器实例不重建" do
    server = FakeBotApiServer.new
    server.delay_get_updates(60.milliseconds)
    server.serve
    dir = gateway_tmp_dir("tg-hot-toggle")
    url = "http://127.0.0.1:#{server.port}"
    on_yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: true)])
    off_yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: false)])
    config_path = dir / "config.yaml"
    File.write(config_path, on_yaml)
    gateway = tg_wire_gateway(tg_wire_config(on_yaml), dir, config_path.to_s)
    begin
      gateway.supervisor.start_all
      wait_for(5.seconds) { server.recorded_offsets.size >= 2 }.should be_true
      first_adapter = gateway.channels.find("telegram", "tg-main").should_not be_nil

      # 无关配置变更热更：运行中的 long-poll 适配器不应被无谓重启
      other_yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: true)], model: "fake/other")
      File.write(config_path, other_yaml)
      gateway.trigger_reload["accepted"].as_bool.should be_true
      gateway.channels.find("telegram", "tg-main").try(&.same?(first_adapter)).should be_true

      # 热更新停用：适配器摘除、监督体摘除、getUpdates 请求数停止增长
      File.write(config_path, off_yaml)
      gateway.trigger_reload["accepted"].as_bool.should be_true
      gateway.channels.find("telegram", "tg-main").should be_nil
      gateway.supervisor.adapter_for("telegram", "tg-main").should be_nil
      sleep 250.milliseconds
      settled = server.recorded_offsets.size
      sleep 400.milliseconds
      server.recorded_offsets.size.should eq(settled)
      row = tg_wire_row(gateway, "tg-main").should_not be_nil
      row["health"].as_s.should eq("disabled")
      row["bound"].as_bool.should be_false

      # 热更新重新启用：恢复绑定并继续轮询
      File.write(config_path, on_yaml)
      gateway.trigger_reload["accepted"].as_bool.should be_true
      gateway.channels.find("telegram", "tg-main").should_not be_nil
      wait_for(5.seconds) { server.recorded_offsets.size > settled }.should be_true
    ensure
      gateway.shutdown
      server.close
      FileUtils.rm_rf(dir)
    end
  end

  it "管理面 accounts.disable / enable 端到端停起轮询且监督体内只有一份实例" do
    server = FakeBotApiServer.new
    server.delay_get_updates(60.milliseconds)
    server.serve
    dir = gateway_tmp_dir("tg-admin-toggle")
    url = "http://127.0.0.1:#{server.port}"
    on_yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: true)])
    config_path = dir / "config.yaml"
    File.write(config_path, on_yaml)
    gateway = tg_wire_gateway(tg_wire_config(on_yaml), dir, config_path.to_s)
    begin
      gateway.supervisor.start_all
      wait_for(5.seconds) { server.recorded_offsets.size >= 2 }.should be_true

      disabled = gateway.ipc.commands.call("accounts.disable",
        ::JSON.parse(%({"channel":"telegram","account_id":"tg-main"})).as_h)
      disabled.try(&.status).should eq(200)
      gateway.channels.find("telegram", "tg-main").should be_nil
      sleep 250.milliseconds
      settled = server.recorded_offsets.size
      sleep 400.milliseconds
      server.recorded_offsets.size.should eq(settled)

      enabled = gateway.ipc.commands.call("accounts.enable",
        ::JSON.parse(%({"channel":"telegram","account_id":"tg-main"})).as_h)
      enabled.try(&.status).should eq(200)
      instances = gateway.supervisor.adapters.select { |a| a.channel_type == "telegram" && a.account_id == "tg-main" }
      instances.size.should eq(1)
      gateway.channels.find("telegram", "tg-main").should_not be_nil
      wait_for(5.seconds) { server.recorded_offsets.size > settled }.should be_true
    ensure
      gateway.shutdown
      server.close
      FileUtils.rm_rf(dir)
    end
  end

  it "热新增与 accounts.create 缺凭据（Q4）Telegram 账号只报 missing 不装配、不炸热更" do
    server = FakeBotApiServer.new
    server.delay_get_updates(60.milliseconds)
    server.serve
    dir = gateway_tmp_dir("tg-q4-create")
    url = "http://127.0.0.1:#{server.port}"
    base_yaml = tg_wire_yaml([tg_wire_acc("tg-main", url, enabled: true)])
    config_path = dir / "config.yaml"
    File.write(config_path, base_yaml)
    gateway = tg_wire_gateway(tg_wire_config(base_yaml), dir, config_path.to_s)
    begin
      main_adapter = gateway.channels.find("telegram", "tg-main").should_not be_nil

      # 热更新文件里直接加一个 allow_missing_credentials 无 token 账号：不装配、不动既有实例
      with_q4 = tg_wire_yaml([
        tg_wire_acc("tg-main", url, enabled: true),
        tg_wire_acc("tg-q4", url, enabled: true, token: nil),
      ])
      File.write(config_path, with_q4)
      gateway.trigger_reload["accepted"].as_bool.should be_true
      gateway.channels.find("telegram", "tg-q4").should be_nil
      gateway.channels.find("telegram", "tg-main").try(&.same?(main_adapter)).should be_true
      tg_wire_row(gateway, "tg-q4").try(&.["health"].as_s).should eq("missing")

      # 经管理面 accounts.create（不带 bot_token）走真实 Gateway apply_config：回 200 missing
      created = gateway.ipc.commands.call("accounts.create",
        ::JSON.parse(%({"channel":"telegram","account_id":"tg-created"})).as_h)
      created.try(&.status).should eq(200)
      (created && created.payload).try(&.["health"].as_s).should eq("missing")
      gateway.channels.find("telegram", "tg-created").should be_nil
      tg_wire_row(gateway, "tg-created").try(&.["bound"].as_bool).should be_false
    ensure
      gateway.shutdown
      server.close
      FileUtils.rm_rf(dir)
    end
  end
end
