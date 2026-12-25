# spec-external-ok: 本机回环 IPC/HTTP + 本地 fake MCP stdio server，无外部网络
require "spec"
require "file_utils"
require "http/client"
require "json"
require "../../../src/sebas"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/cli/mcp_servers_command"
require "../../../src/platform/cli/mcp"
require "../../mcp/support/wp2_helpers"

private def mcp1018_gateway_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-gateway-mcp-admin", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def mcp1018_gateway_yaml(servers : String) : String
  [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    tools:",
    "      allow: [\"*\", \"mcp.srv.echo\"]",
    servers,
  ].join("\n") + "\n"
end

private def mcp1018_gateway_server_yaml : String
  [
    "mcp:",
    "  servers:",
    "    srv:",
    "      transport: stdio",
    "      command: #{Wp2Helpers::FakeBin.wp2.to_json}",
    "      args: [\"basic\"]",
    "      timeout_ms: 5000",
    "      idle_timeout_ms: 300000",
    "      max_concurrent_calls: 2",
  ].join("\n") + "\n"
end

private def mcp1018_gateway_http(port : Int32, path : String, token : String? = "tok-gw-mcp") : HTTP::Client::Response
  headers = HTTP::Headers{"Accept" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  HTTP::Client.get("http://127.0.0.1:#{port}#{path}", headers: headers)
end

module Sebas
  describe "Gateway MCP 只读管理面装配（M12-WP3 #1018，E12/E14）" do
    it "Gateway 注入当前 RuntimeSnapshot：HTTP/IPC/CLI 同源；reload 后读到新 generation 与删除结果" do
      dir = mcp1018_gateway_dir("run")
      config_path = dir / "config.yaml"
      File.write(config_path, mcp1018_gateway_yaml(mcp1018_gateway_server_yaml))
      previous_token = ENV["SEBAS_HTTP_TOKEN"]?
      previous_config = Platform::Config::CURRENT.get
      ENV["SEBAS_HTTP_TOKEN"] = "tok-gw-mcp"
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      options.drain_timeout = 2.seconds
      config = Platform::Config::Loader.from_content(File.read(config_path))
      gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s, mcp_manager_options: options) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"]).as(Providers::Provider)
      end
      begin
        gateway.run
        Wp2Helpers.wait_until(5.seconds) { gateway.mcp_runtime.generation == 1_i64 && gateway.mcp_runtime.server_status("srv").try(&.state) == Mcp::Client::ServerState::Ready }.should be_true
        port = gateway.http.port

        list = mcp1018_gateway_http(port, "/api/v1/mcp.servers.list")
        list.status_code.should eq(200)
        list_json = JSON.parse(list.body)
        list_json["generation"].as_i64.should eq(1_i64)
        servers = list_json["servers"].as_a
        servers.size.should eq(1)
        servers[0]["server_id"].as_s.should eq("srv")
        servers[0]["state"].as_s.should eq("ready")
        servers[0]["transport"].as_s.should eq("stdio")
        servers[0]["tool_count"].as_i64.should be >= 1

        get = mcp1018_gateway_http(port, "/api/v1/mcp.servers.get?server_id=srv")
        get.status_code.should eq(200)
        get_body = get.body
        get_json = JSON.parse(get_body)
        get_json["config"]["tool_policy"].as_s.should eq("default-deny")
        get_body.should_not contain("tok-gw-mcp")
        get_body.should_not contain(Wp2Helpers::FakeBin.wp2)

        tools = mcp1018_gateway_http(port, "/api/v1/mcp.bridge.tools.list")
        tools.status_code.should eq(200)
        tool_names = JSON.parse(tools.body)["tools"].as_a.map(&.["name"].as_s)
        tool_names.should contain("mcp.srv.echo")

        missing_call = mcp1018_gateway_http(port, "/api/v1/mcp.calls.get?request_id=missing")
        missing_call.status_code.should eq(404)
        JSON.parse(missing_call.body)["error"].as_s.should contain("not_found")
        mcp1018_gateway_http(port, "/api/v1/mcp.servers.list", token: nil).status_code.should eq(401)

        output = IO::Memory.new
        errors = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["list"], dir, stdout: output, stderr: errors).should eq(0)
        errors.to_s.should be_empty
        output.to_s.should contain("server_id=srv")
        output.to_s.should contain("state=ready")
        output.to_s.should contain("generation=1")
        output.to_s.should_not contain(Wp2Helpers::FakeBin.wp2)

        output = IO::Memory.new
        errors = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["get", "srv"], dir, stdout: output, stderr: errors).should eq(0)
        output.to_s.should contain("state: ready")
        output.to_s.should contain("config: transport=stdio")
        output.to_s.should contain("discovery_errors: none")
        output.to_s.should_not contain(Wp2Helpers::FakeBin.wp2)
        output.to_s.should_not contain("tok-gw-mcp")

        output = IO::Memory.new
        errors = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["get", "missing"], dir, stdout: output, stderr: errors).should eq(1)
        output.to_s.should be_empty
        errors.to_s.should contain("not_found")

        # reload 删除 server：读视图必须立即切到新 generation，不能留旧目录副本
        File.write(config_path, mcp1018_gateway_yaml("mcp:\n  servers: {}\n"))
        reload = gateway.trigger_reload
        reload["accepted"].as_bool.should be_true
        gateway.mcp_runtime.generation.should eq(2_i64)
        after_list = mcp1018_gateway_http(port, "/api/v1/mcp.servers.list")
        after_list.status_code.should eq(200)
        after_json = JSON.parse(after_list.body)
        after_json["generation"].as_i64.should eq(2_i64)
        after_json["servers"].as_a.should be_empty
        after_missing = mcp1018_gateway_http(port, "/api/v1/mcp.servers.get?server_id=srv")
        after_missing.status_code.should eq(404)
        after_tools = mcp1018_gateway_http(port, "/api/v1/mcp.bridge.tools.list")
        after_tools.status_code.should eq(200)
        JSON.parse(after_tools.body)["tools"].as_a.should be_empty

        output = IO::Memory.new
        errors = IO::Memory.new
        Platform::CLI::McpServersCommand.run(["list"], dir, stdout: output, stderr: errors).should eq(0)
        output.to_s.should contain("none configured")
        output.to_s.should contain("generation=2")
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous_config)
        if previous_token
          ENV["SEBAS_HTTP_TOKEN"] = previous_token
        else
          ENV.delete("SEBAS_HTTP_TOKEN")
        end
        FileUtils.rm_rf(dir)
      end
    end
  end
end
