# spec-external-ok: 本机回环 IPC/HTTP + 本地 fake MCP stdio server，无外部网络
require "spec"
require "file_utils"
require "http/client"
require "json"
require "socket"
require "uri"
require "../../src/sebas"
require "../../src/admin/ipc/server"
require "../../src/admin/http/server"
require "../../src/admin/tui/client"
require "../../src/admin/service/mcp_view"
require "../../src/tools/executor"
require "../mcp/support/wp2_helpers"

private def mcp1018_transport_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-mcp-admin-transport", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

private def mcp1018_http(server : Sebas::Admin::HTTP::Server, method : String, path : String,
                         token : String? = nil) : HTTP::Client::Response
  headers = HTTP::Headers{"Content-Type" => "application/json"}
  headers["Authorization"] = "Bearer #{token}" if token
  url = "http://127.0.0.1:#{server.port}#{path}"
  case method
  when "GET"  then HTTP::Client.get(url, headers: headers)
  when "POST" then HTTP::Client.post(url, headers: headers, body: "{}")
  else             raise "unsupported method #{method}"
  end
end

private def mcp1018_ipc_raw(port : Int32, token : String?, type : String,
                            params : Hash(String, JSON::Any) = {} of String => JSON::Any) : JSON::Any
  socket = TCPSocket.new("127.0.0.1", port)
  socket.sync = true
  socket.read_timeout = 5.seconds
  begin
    hello = {
      "type"     => JSON::Any.new("hello"),
      "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
      "version"  => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
      "caps"     => JSON::Any.new([] of JSON::Any),
    }
    hello["token"] = JSON::Any.new(token) if token
    socket.puts(JSON::Any.new(hello).to_json)
    socket.gets || raise "no handshake ack"
    frame = params.dup
    frame["type"] = JSON::Any.new(type)
    frame["id"] = JSON::Any.new("mcp1018-#{type}")
    socket.puts(JSON::Any.new(frame).to_json)
    line = socket.gets || raise "no response for #{type}"
    JSON.parse(line)
  ensure
    socket.close
  end
end

module Sebas
  describe "MCP 只读管理命令 IPC/HTTP 同形与认证（M12-WP3 #1018，E12/E14）" do
    it "四命令在 IPC 与 HTTP 返回同一 JSON；无 token 401；not_found/invalid 状态一致；mcp.tools.* 对照组不变" do
      dir = mcp1018_transport_dir("dual")
      store = Platform::Store::Store.new(dir / "sebas.db")
      config = Wp2Helpers.mcp_config(Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 5_i64, options)
      manager.start(3.seconds)
      snapshot = Mcp::Client::RuntimeSnapshot.new(5_i64, config, manager).commit!
      ipc = Admin::IPC::Server.new(store, dir, port: 0, token: "tok-mcp") { {} of String => JSON::Any }
      channels = Channels::Registry.new
      http = Admin::HTTP::Server.new(channels, Admin::IPC::EventTap.new, "127.0.0.1", 0, "token", "tok-mcp") do
        {} of String => JSON::Any
      end
      http.commands = ipc.commands
      ipc.commands.mcp_view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      ipc.mcp_executor = Tools::Executor.new(Tools::Registry.new, channels)
      ipc.mcp_tool_lister = -> { ["facade.tool"] of String }
      ipc.listen
      http.listen
      begin
        Wp2Helpers.wait_until(3.seconds) { manager.server_status("srv").try(&.state) == Mcp::Client::ServerState::Ready }.should be_true
        ctx, call_store = Wp2Helpers.ctx(dir / "call")
        begin
          manager.call_tool("srv", "echo", JSON.parse("{}"), ctx, "req-transport")
        ensure
          call_store.close
        end

        client = Admin::TUI::Client.new(ipc.discovery_path)
        client.handshake.should_not be_nil
        begin
          cases = [
            {"mcp.servers.list", {} of String => JSON::Any, "/api/v1/mcp.servers.list"},
            {"mcp.servers.get", {"server_id" => JSON::Any.new("srv")}, "/api/v1/mcp.servers.get?server_id=srv"},
            {"mcp.bridge.tools.list", {} of String => JSON::Any, "/api/v1/mcp.bridge.tools.list"},
            {"mcp.calls.get", {"request_id" => JSON::Any.new("req-transport")}, "/api/v1/mcp.calls.get?request_id=req-transport"},
          ]
          cases.each do |command, params, path|
            ipc_response = client.request(command, params).should_not be_nil
            ipc_response["ok"].as_bool.should be_true
            http_response = mcp1018_http(http, "GET", path, token: "tok-mcp")
            http_response.status_code.should eq(200)
            JSON.parse(http_response.body).should eq(ipc_response["payload"])
          end

          # 错误路径：同样的 status/error，HTTP 401 无 token，IPC 无 hello token 拒绝
          ipc_missing = client.request("mcp.servers.get", {"server_id" => JSON::Any.new("missing")}).should_not be_nil
          ipc_missing["ok"].as_bool.should be_false
          ipc_missing["status"].as_i.should eq(404)
          http_missing = mcp1018_http(http, "GET", "/api/v1/mcp.servers.get?server_id=missing", token: "tok-mcp")
          http_missing.status_code.should eq(404)
          JSON.parse(http_missing.body)["error"].as_s.should eq(ipc_missing["error"].as_s)

          ipc_invalid = client.request("mcp.calls.get", {} of String => JSON::Any).should_not be_nil
          ipc_invalid["status"].as_i.should eq(400)
          http_invalid = mcp1018_http(http, "GET", "/api/v1/mcp.calls.get", token: "tok-mcp")
          http_invalid.status_code.should eq(400)
          JSON.parse(http_invalid.body)["error"].as_s.should eq(ipc_invalid["error"].as_s)

          mcp1018_http(http, "GET", "/api/v1/mcp.servers.list").status_code.should eq(401)
          no_auth = mcp1018_ipc_raw(ipc.port, nil, "mcp.servers.list")
          no_auth["ok"].as_bool.should be_false
          no_auth["error"].as_s.should contain("authenticated")

          # 既有 mcp.tools.* 对照组：仍走 IPC 专有帧与既有 Server Facade 语义，不是 REGISTRY/HTTP 命令
          Admin::Service::Commands.known?("mcp.tools.list").should be_false
          Admin::Service::Commands.known?("mcp.tools.call").should be_false
          facade = mcp1018_ipc_raw(ipc.port, "tok-mcp", "mcp.tools.list", {
            "principal" => JSON::Any.new({
              "session_key" => JSON::Any.new("agent:main:test-acc:email:peer@example.com"),
              "account_id"  => JSON::Any.new("test-acc"),
            } of String => JSON::Any),
          })
          facade["ok"].as_bool.should be_true
          facade["payload"]["tools"].as_a.map(&.as_s).should eq(["facade.tool"])
          mcp1018_http(http, "GET", "/api/v1/mcp.tools.list", token: "tok-mcp").status_code.should eq(404)
        ensure
          client.close
        end
      ensure
        http.close
        ipc.close
        manager.stop(Time::Span.zero)
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "degraded 状态与空配置不伪装成 healthy/0，字段缺失保持 null" do
      dir = mcp1018_transport_dir("degraded")
      config = Wp2Helpers.mcp_config("servers:\n  bad:\n    transport: stdio\n    command: #{Wp2Helpers::FakeBin.wp2.to_json}\n    args: [\"bad_handshake\"]\n    timeout_ms: 5000\n    idle_timeout_ms: 0\n")
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 2.seconds
      manager = Mcp::Client::Manager.new(config, 2_i64, options)
      manager.start(2.seconds)
      snapshot = Mcp::Client::RuntimeSnapshot.new(2_i64, config, manager).commit!
      view = Admin::Service::McpView.new(-> { snapshot.as(Mcp::Client::RuntimeSnapshot?) })
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        status = view.servers_get({"server_id" => JSON::Any.new("bad")})
        status.status.should eq(200)
        payload = status.payload || raise "missing server payload"
        payload["state"].as_s.should eq("degraded")
        payload["enabled"].as_bool.should be_true
        payload["protocol_version"].raw.should be_nil
        payload["latency_ms"].raw.should be_nil
        payload["last_error"].as_s.should_not be_empty
        payload["tool_count"].as_i64.should eq(0_i64)
        payload["discovery_errors"].as_a.should be_empty

        tools = view.bridge_tools_list({"server_id" => JSON::Any.new("bad")})
        tools.status.should eq(200)
        (tools.payload || raise "missing tools payload")["tools"].as_a.should be_empty
      ensure
        store.close
        manager.stop(Time::Span.zero)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
