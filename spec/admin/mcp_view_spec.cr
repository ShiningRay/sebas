# spec-external-ok: 本地 fake MCP stdio server 与隔离临时目录，无外部网络
require "spec"
require "file_utils"
require "json"
require "../../src/sebas"
require "../../src/admin/service/commands"
require "../../src/admin/service/mcp_view"
require "../../src/mcp/client/runtime_snapshot"
require "../../src/platform/config/schema"
require "../../src/platform/store/store"
require "../mcp/support/wp2_helpers"

private def mcp1018_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-mcp-view-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def mcp1018_ok(result : Sebas::Admin::Service::Result?) : Hash(String, JSON::Any)
  value = result || raise "missing service result"
  value.status.should eq(200)
  value.payload || raise "missing service payload"
end

private def mcp1018_empty_snapshot : {Sebas::Mcp::Client::RuntimeSnapshot, Sebas::Mcp::Client::Manager}
  config = Sebas::Platform::Config::McpConfig.from_yaml("servers: {}\n")
  manager = Sebas::Mcp::Client::Manager.new(config, 1_i64)
  {Sebas::Mcp::Client::RuntimeSnapshot.new(1_i64, config, manager), manager}
end

module Sebas
  describe "MCP Client 只读管理视图（M12-WP3 #1018，契约 §8.1/§11 E12–E14）" do
    it "未注入视图或运行时不可用返回 501 unavailable，不伪装成空列表" do
      dir = mcp1018_dir("unwired")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        commands = Admin::Service::Commands.new(store, dir)
        %w[mcp.servers.list mcp.servers.get mcp.bridge.tools.list mcp.calls.get].each do |name|
          result = commands.call(name, {} of String => JSON::Any)
          value = result || raise "missing command result"
          value.status.should eq(501)
          value.error.to_s.should contain("not wired")
        end

        view = Admin::Service::McpView.new(-> { nil.as(Mcp::Client::RuntimeSnapshot?) })
        view.servers_list({} of String => JSON::Any).status.should eq(501)
        view.servers_get({"server_id" => JSON::Any.new("srv")}).status.should eq(501)
        view.bridge_tools_list({} of String => JSON::Any).status.should eq(501)
        view.calls_get({"request_id" => JSON::Any.new("x")}).status.should eq(501)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "空配置快照：servers/tools 返回空数组与 generation，calls.get 仍按 not_found 报错" do
      snapshot, _manager = mcp1018_empty_snapshot
      view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })

      list = mcp1018_ok(view.servers_list({} of String => JSON::Any))
      list["generation"].as_i64.should eq(1_i64)
      list["servers"].as_a.should be_empty

      tools = mcp1018_ok(view.bridge_tools_list({} of String => JSON::Any))
      tools["generation"].as_i64.should eq(1_i64)
      tools["tools"].as_a.should be_empty

      unknown = view.calls_get({"request_id" => JSON::Any.new("missing")})
      unknown.status.should eq(404)
      unknown.error.to_s.should contain("not_found")
    end

    it "状态、安全配置摘要与发现错误有界脱敏；非法/未知 server_id 显式报错" do
      dir = mcp1018_dir("state")
      yaml = Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"],
        "  http_disabled:\n" \
        "    enabled: false\n" \
        "    transport: streamable-http\n" \
        "    url: \"https://example.com/mcp?secret=url-secret\"\n" \
        "    auth:\n" \
        "      mode: oauth\n" \
        "      client_id: client-secret-id\n" \
        "      scopes: [read]\n" \
        "      token_ref: mcp/http_disabled/token\n")
      config = Wp2Helpers.mcp_config(yaml)
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 7_i64, options)
      manager.start(3.seconds)
      snapshot = Mcp::Client::RuntimeSnapshot.new(7_i64, config, manager).commit!
      view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      begin
        Wp2Helpers.wait_until(3.seconds) { manager.server_status("srv").try(&.state) == Mcp::Client::ServerState::Ready }.should be_true

        list = mcp1018_ok(view.servers_list({} of String => JSON::Any))
        list["generation"].as_i64.should eq(7_i64)
        servers = list["servers"].as_a
        servers.size.should eq(2)
        srv = servers.find! { |item| item["server_id"].as_s == "srv" }
        srv["transport"].as_s.should eq("stdio")
        srv["enabled"].as_bool.should be_true
        srv["state"].as_s.should eq("ready")
        srv["protocol_version"].as_s.should eq("2026-07-28")
        srv["latency_ms"].as_i64.should be >= 0
        srv["tool_count"].as_i64.should eq(1)
        srv["resource_count"].as_i64.should eq(1)
        srv["template_count"].as_i64.should eq(0)
        srv["prompt_count"].as_i64.should eq(1)
        srv["generation"].as_i64.should eq(7_i64)
        srv["last_error"].raw.should be_nil

        disabled = servers.find! { |item| item["server_id"].as_s == "http_disabled" }
        disabled["enabled"].as_bool.should be_false
        disabled["state"].as_s.should eq("disabled")

        get = mcp1018_ok(view.servers_get({"server_id" => JSON::Any.new("srv")}))
        get["server_id"].as_s.should eq("srv")
        get["discovery_errors"].as_a.should be_empty
        config_summary = get["config"].as_h
        config_summary["transport"].as_s.should eq("stdio")
        config_summary["tool_policy"].as_s.should eq("default-deny")
        config_summary["timeout_ms"].as_i64.should eq(5000_i64)
        config_summary["max_concurrent_calls"].as_i64.should eq(2_i64)
        config_summary["idle_timeout_ms"].as_i64.should eq(0_i64)
        config_summary["auth"].raw.should be_nil
        get.to_json.should_not contain("SECRET")
        get.to_json.should_not contain(Wp2Helpers::FakeBin.wp2)
        get.to_json.should_not contain("\"env\"")

        http_get = mcp1018_ok(view.servers_get({"server_id" => JSON::Any.new("http_disabled")}))
        http_get.to_json.should_not contain("url-secret")
        http_get.to_json.should_not contain("mcp/http_disabled/token")
        http_get.to_json.should_not contain("client-secret-id")
        http_auth = http_get["config"]["auth"].as_h
        http_auth["mode"].as_s.should eq("oauth")
        http_auth["scopes"].as_a.map(&.as_s).should eq(["read"])
        http_get["config"]["transport"].as_s.should eq("streamable-http")

        unknown = view.servers_get({"server_id" => JSON::Any.new("missing")})
        unknown.status.should eq(404)
        unknown.error.to_s.should contain("not_found")
        view.servers_get({} of String => JSON::Any).status.should eq(400)
        view.servers_get({"server_id" => JSON::Any.new("")}).status.should eq(400)
        view.servers_get({"server_id" => JSON::Any.new(123_i64)}).status.should eq(400)
      ensure
        manager.stop(Time::Span.zero)
        FileUtils.rm_rf(dir)
      end
    end

    it "桥接工具列表：可见工具含风险/审批策略/schema 摘要；冲突项标 visible=false + conflict；calls.get 只回安全摘要" do
      dir = mcp1018_dir("tools-calls")
      config = Wp2Helpers.mcp_config(Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 3_i64, options)
      manager.start(3.seconds)
      snapshot = Mcp::Client::RuntimeSnapshot.new(3_i64, config, manager).commit!
      view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      conflicted = Admin::Service::McpView.new(
        -> { snapshot.as(Mcp::Client::RuntimeSnapshot?) },
        -> { Set{"mcp.srv.echo"} })
      begin
        Wp2Helpers.wait_until(3.seconds) { manager.server_status("srv").try(&.state) == Mcp::Client::ServerState::Ready }.should be_true

        payload = mcp1018_ok(view.bridge_tools_list({} of String => JSON::Any))
        tools = payload["tools"].as_a
        echo = tools.find! { |item| item["name"].as_s == "mcp.srv.echo" }
        echo["server_id"].as_s.should eq("srv")
        echo["remote_name"].as_s.should eq("echo")
        echo["kind"].as_s.should eq("remote")
        echo["source"].as_s.should eq("mcp")
        echo["risk"].as_s.should eq("high")
        echo["replay"].as_s.should eq("effectful")
        echo["side_effect"].as_s.should eq("net_write")
        echo["approval_required"].as_bool.should be_false
        echo["approval_policy"].as_s.should eq("none")
        echo["visible"].as_bool.should be_true
        echo["excluded_reason"].raw.should be_nil
        schema = echo["schema_summary"].as_h
        schema["type"].as_s.should eq("object")
        schema["properties"].as_a.should be_empty
        schema["property_count"].as_i64.should eq(0_i64)
        schema["bytes"].as_i64.should be > 0
        schema["digest"].as_s.should start_with("sha256:")
        tools.any? { |item| item["name"].as_s == "mcp.srv.resource.list" && item["kind"].as_s == "generic" }.should be_true

        filtered = mcp1018_ok(view.bridge_tools_list({"server_id" => JSON::Any.new("srv")}))
        filtered["tools"].as_a.all? { |item| item["server_id"].as_s == "srv" }.should be_true
        view.bridge_tools_list({"server_id" => JSON::Any.new("missing")}).status.should eq(404)
        view.bridge_tools_list({"server_id" => JSON::Any.new("")}).status.should eq(400)

        conflict_payload = mcp1018_ok(conflicted.bridge_tools_list({} of String => JSON::Any))
        conflict = conflict_payload["tools"].as_a.find! { |item| item["name"].as_s == "mcp.srv.echo" }
        conflict["visible"].as_bool.should be_false
        conflict["excluded_reason"].as_s.should eq("conflict")
        conflict["risk"].as_s.should eq("high")
        conflict["schema_summary"]["digest"].as_s.should start_with("sha256:")

        get = mcp1018_ok(conflicted.servers_get({"server_id" => JSON::Any.new("srv")}))
        errors = get["discovery_errors"].as_a.map(&.as_s)
        errors.should contain("tool name conflict: mcp.srv.echo")

        ctx, store = Wp2Helpers.ctx(dir)
        begin
          manager.call_tool("srv", "echo", JSON.parse("{}"), ctx, "req-1018")
          call = mcp1018_ok(view.calls_get({"request_id" => JSON::Any.new("req-1018")}))
          call["request_id"].as_s.should eq("req-1018")
          call["server_id"].as_s.should eq("srv")
          call["tool"].as_s.should eq("echo")
          call["status"].as_s.should eq("completed")
          call["duration_ms"].as_i64.should be >= 0
          call["error_code"].raw.should be_nil
          summary = call["summary"].as_h
          summary["category"].as_s.should eq("ok")
          summary["bytes"].as_i64.should be > 0
          summary["digest"].as_s.should_not be_empty
          summary["truncated"].as_bool.should be_false
          call.to_json.should_not contain("pong:echo")
        ensure
          store.close
        end

        missing = view.calls_get({"request_id" => JSON::Any.new("no-such-call")})
        missing.status.should eq(404)
        missing.error.to_s.should contain("not_found")
        view.calls_get({} of String => JSON::Any).status.should eq(400)
        view.calls_get({"request_id" => JSON::Any.new("   ")}).status.should eq(400)
        view.calls_get({"request_id" => JSON::Any.new(9_i64)}).status.should eq(400)
      ensure
        manager.stop(Time::Span.zero)
        FileUtils.rm_rf(dir)
      end
    end

    it "examples/mcp/client.example.yaml 双 transport 安全样例可经 Loader 装载" do
      example = File.expand_path("../../examples/mcp/client.example.yaml", __DIR__)
      yaml = File.read(example)
      config = Platform::Config::Loader.from_content(yaml, config_dir: Path[File.dirname(example)])
      config.mcp.servers.size.should eq(2)
      local = config.mcp.servers["local-demo"]
      local.transport.should eq("stdio")
      local.enabled?.should be_false
      local.tool_policy.should eq("default-deny")
      local.env.should eq({"LANG" => "C.UTF-8"})
      remote = config.mcp.servers["remote-demo"]
      remote.transport.should eq("streamable-http")
      remote.enabled?.should be_false
      auth = remote.auth || raise "missing remote auth"
      auth.mode.should eq("oauth")
      auth.token_ref.should eq("mcp/remote-demo/oauth")
      allow = config.agents["main"].tools.try(&.allow) || [] of String
      allow.should contain("mcp.local-demo.echo")
      allow.should contain("*")
      yaml.should_not contain("Bearer ")
      yaml.should_not contain("sk-")
      yaml.should_not contain("password")
    end

    it "dirty 目录：非法/重复条目隔离计数，错误有界，bridge 表不泄露大描述正文" do
      dir = mcp1018_dir("dirty")
      config = Wp2Helpers.mcp_config(Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["dirty"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 6_i64, options)
      manager.start(3.seconds)
      snapshot = Mcp::Client::RuntimeSnapshot.new(6_i64, config, manager).commit!
      view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      begin
        Wp2Helpers.wait_until(3.seconds) { manager.server_status("srv").try(&.state) == Mcp::Client::ServerState::Ready }.should be_true
        get = mcp1018_ok(view.servers_get({"server_id" => JSON::Any.new("srv")}))
        get["tool_count"].as_i64.should eq(2_i64)
        errors = get["discovery_errors"].as_a.map(&.as_s)
        errors.size.should be > 0
        errors.size.should be <= Mcp::Client::ServerRuntime::MAX_DISCOVERY_ERRORS
        errors.join("\n").should contain("duplicate tool name")
        errors.join("\n").should contain("bad`name")
        get.to_json.should_not contain("x" * 200)

        payload = mcp1018_ok(view.bridge_tools_list({} of String => JSON::Any))
        tools = payload["tools"].as_a
        visible_names = tools.select(&.["visible"].as_bool).map(&.["name"].as_s)
        visible_names.should contain("mcp.srv.good")
        visible_names.should contain("mcp.srv.after")
        visible_names.any?(&.includes?("bad")).should be_false
        payload.to_json.bytesize.should be < 32_768
        payload.to_json.should_not contain("x" * 200)
      ensure
        manager.stop(Time::Span.zero)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
