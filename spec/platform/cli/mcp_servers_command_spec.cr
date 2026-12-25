# spec-external-ok: 本机回环 IPC + 隔离临时目录，无外部网络；disabled 配置不启动远端
require "spec"
require "file_utils"
require "json"
require "../../../src/sebas"
require "../../../src/platform/cli/mcp_servers_command"
require "../../../src/platform/cli/mcp"

private def mcp1018_cli_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-mcp-cli", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def mcp1018_cli_disabled_snapshot(generation : Int64 = 4_i64) : {Sebas::Mcp::Client::RuntimeSnapshot, Sebas::Mcp::Client::Manager}
  yaml = <<-YAML
    servers:
      srv:
        enabled: false
        transport: stdio
        command: "/nonexistent/secret-command --token cli-secret-token"
        args: ["--flag", "cli-secret-arg"]
        env:
          SECRET_ENV: "cli-secret-env"
        timeout_ms: 5000
        idle_timeout_ms: 0
        max_concurrent_calls: 2
    YAML
  config = Sebas::Platform::Config::McpConfig.from_yaml(yaml)
  manager = Sebas::Mcp::Client::Manager.new(config, generation)
  manager.start(Time::Span.zero)
  {Sebas::Mcp::Client::RuntimeSnapshot.new(generation, config, manager).commit!, manager}
end

module Sebas
  describe "sebas mcp servers CLI（M12-WP3 #1018，契约 §8.2/E12）" do
    it "render 函数人读渲染同一载荷；缺失字段显示 unknown，空/错误不伪装健康或 0" do
      Platform::CLI::McpServersCommand::USAGE.should contain("servers list")
      Platform::CLI::McpCommand::USAGE.should contain("servers list")
      Platform::CLI::McpCommand::USAGE.should contain("servers get")
      Platform::CLI::McpCommand::USAGE.should contain("serve")

      empty = JSON.parse(%({"generation": 2, "servers": []}))
      text = Platform::CLI::McpServersCommand.render_servers_list(empty)
      text.should contain("none configured")
      text.should contain("generation=2")

      degraded = JSON.parse(%({"generation":9,"servers":[{"server_id":"srv","transport":"stdio","enabled":true,"state":"degraded","protocol_version":null,"latency_ms":null,"last_error":"initialize failed: Bearer abc123","tool_count":0,"resource_count":0,"template_count":0,"prompt_count":0,"generation":9}]}))
      text = Platform::CLI::McpServersCommand.render_servers_list(degraded)
      text.should contain("server_id=srv")
      text.should contain("state=degraded")
      text.should contain("protocol_version=unknown")
      text.should contain("latency_ms=unknown")
      text.should contain("last_error=initialize failed")

      missing = JSON.parse(%({"servers": [{"server_id": "x", "state": "ready"}]}))
      missing_text = Platform::CLI::McpServersCommand.render_servers_list(missing)
      missing_text.should contain("latency_ms=unknown")
      missing_text.should contain("tools=unknown")
      missing_text.should_not contain("tools=0")
      missing_text.should contain("generation=unknown")

      server = JSON.parse(%({"server_id":"srv","state":"degraded","transport":"streamable-http","enabled":true,"protocol_version":null,"latency_ms":null,"generation":3,"reconnect_attempts":2,"tool_count":0,"resource_count":0,"template_count":0,"prompt_count":0,"last_error":"discovery failed","config":{"transport":"streamable-http","enabled":true,"tool_policy":"default-deny","timeout_ms":5000,"max_concurrent_calls":2,"max_response_bytes":1024,"idle_timeout_ms":null,"auth":{"mode":"oauth","scopes":["read"]}},"discovery_errors":["tool bad: invalid name"]}))
      server_text = Platform::CLI::McpServersCommand.render_server(server)
      server_text.should contain("state: degraded")
      server_text.should contain("protocol_version: unknown")
      server_text.should contain("latency_ms: unknown")
      server_text.should contain("config: transport=streamable-http")
      server_text.should contain("auth=mode=oauth scopes=[\"read\"]")
      server_text.should contain("discovery_errors: 1")
      server_text.should contain("tool bad: invalid name")

      no_config = JSON.parse(%({"server_id": "srv", "state": "degraded", "discovery_errors": []}))
      no_config_text = Platform::CLI::McpServersCommand.render_server(no_config)
      no_config_text.should contain("config: unavailable")
      no_config_text.should contain("discovery_errors: none")
      no_config_text.should contain("tools=unknown")

      Platform::CLI::McpServersCommand.render_servers_list(JSON.parse("{}"))
        .should contain("unavailable: invalid mcp.servers.list payload")
    end

    it "经既有 IPC client 调共享服务；不同子命令渲染状态；未知与未连接显式报错" do
      dir = mcp1018_cli_dir("e2e")
      snapshot, manager = mcp1018_cli_disabled_snapshot
      store = Platform::Store::Store.new(dir / "sebas.db")
      ipc = Admin::IPC::Server.new(store, dir, port: 0, token: "tok-cli") { {} of String => JSON::Any }
      ipc.commands.mcp_view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      ipc.listen
      begin
        output = IO::Memory.new
        err = IO::Memory.new
        code = Platform::CLI::McpServersCommand.run(["list"], dir, stdout: output, stderr: err)
        code.should eq(0)
        err.to_s.should be_empty
        list_text = output.to_s
        list_text.should contain("generation=4")
        list_text.should contain("server_id=srv")
        list_text.should contain("state=disabled")
        list_text.should contain("enabled=false")
        list_text.should contain("latency_ms=unknown")
        list_text.should_not contain("cli-secret-token")
        list_text.should_not contain("cli-secret-env")
        list_text.should_not contain("cli-secret-arg")

        output = IO::Memory.new
        err = IO::Memory.new
        code = Platform::CLI::McpServersCommand.run(["get", "srv"], dir, stdout: output, stderr: err)
        code.should eq(0)
        err.to_s.should be_empty
        get_text = output.to_s
        get_text.should contain("server_id: srv")
        get_text.should contain("state: disabled")
        get_text.should contain("protocol_version: unknown")
        get_text.should contain("latency_ms: unknown")
        get_text.should contain("config: transport=stdio enabled=false tool_policy=default-deny")
        get_text.should contain("auth=none")
        get_text.should contain("discovery_errors: none")
        get_text.should_not contain("secret")
        get_text.should_not contain("/nonexistent")

        output = IO::Memory.new
        err = IO::Memory.new
        code = Platform::CLI::McpServersCommand.run(["get", "missing"], dir, stdout: output, stderr: err)
        code.should eq(1)
        output.to_s.should be_empty
        err.to_s.should contain("error: not_found: mcp server missing")

        output = IO::Memory.new
        err = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["list", "extra"], dir, stdout: output, stderr: err).should eq(1)
        err.to_s.should contain("usage:")

        output = IO::Memory.new
        err = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["bogus"], dir, stdout: output, stderr: err).should eq(1)
        err.to_s.should contain("usage:")
      ensure
        ipc.close
        manager.stop(Time::Span.zero)
        store.close
      end

      missing_dir = mcp1018_cli_dir("missing")
      begin
        output = IO::Memory.new
        err = IO::Memory.new
        code = Platform::CLI::McpServersCommand.run(["list"], missing_dir, stdout: output, stderr: err)
        code.should eq(1)
        output.to_s.should be_empty
        err.to_s.should contain("unavailable: gateway not running")
        err.to_s.should_not contain("not_found")
      ensure
        FileUtils.rm_rf(missing_dir)
      end
    end
  end
end
