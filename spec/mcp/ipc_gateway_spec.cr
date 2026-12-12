require "spec"
require "json"
require "file_utils"
require "../../src/sebas"
require "../../src/admin/ipc/server"
require "../../src/mcp/server/auth"
require "../../src/mcp/server/catalog"
require "../../src/mcp/server/facade"
require "../../src/mcp/server/ipc_executor"
require "../../src/mcp/server/principal"

include Sebas::Mcp::Server

# `tools/call` 经 gateway IPC 的端到端（M8.3-WP8 收尾，契约 §9.1）：
# Facade（`/mcp` 的协议面）→ IpcExecutor（HTTP 与 stdio 共用）→ 真 IPC server
# → 真 Executor → 真工具。不 mock 任何一跳，验的是生产装配形状。
private class GatewayEchoTool < Sebas::Tools::Tool
  def initialize
    super("echo", "回显", Sebas::Tools::ReplaySemantics::Safe, Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("echo:#{args["q"]?.try(&.as_s?)}")
  end
end

private def gateway_principal : Principal
  Principal.new(id: "ext", agent_id: "main", account_id: "local", session_key: "s-mcp-ipc",
    allowed_tools: ["echo"])
end

# 起真 gateway IPC（真 Store + 真 Executor），返回 {facade, ipc, server, store}。
private def with_gateway_ipc(&block : (Facade, IpcExecutor, Sebas::Admin::IPC::Server, Sebas::Platform::Store::Store) -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-mcp-ipc-spec", Random::Secure.hex(4)]
  FileUtils.mkdir_p(dir)
  store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
  registry = Sebas::Tools::Registry.new
  registry.register(GatewayEchoTool.new)
  executor = Sebas::Tools::Executor.new(registry, Sebas::Channels::Registry.new)
  server = Sebas::Admin::IPC::Server.new(store, dir, port: 0) { {} of String => JSON::Any }
  server.mcp_executor = executor
  server.mcp_tool_lister = -> { registry.names }
  server.listen
  begin
    ipc = IpcExecutor.new("127.0.0.1", server.port, server.token)
    facade = Facade.new("sebas", "spec", ->(name : String, args : JSON::Any, p : Principal) { ipc.call(name, args, p) },
      ->(p : Principal) { ipc.list(p) },
      ->(_p : Principal) { [] of ExposedResource },
      ->(uri : String, _p : Principal) : String { raise UnknownResource.new(uri) },
      ->(_p : Principal) { [] of ExposedPrompt },
      ->(name : String, _p : Principal) : String { raise UnknownPrompt.new(name) })
    block.call(facade, ipc, server, store)
  ensure
    server.close
    store.close
  end
end

module Sebas
  describe "MCP tools/call 经 gateway IPC 端到端（M8.3-WP8）" do
    it "tools/call 由 gateway 侧 Executor 执行并回传 content" do
      with_gateway_ipc do |facade, _ipc, _server, _store|
        response = facade.handle(
          %q({"jsonrpc":"2.0","id":"1","method":"tools/call","params":{"name":"echo","arguments":{"q":"hello"}}}),
          gateway_principal)
        response.status.should eq 200
        body = JSON.parse(response.body)
        body["result"]["content"][0]["text"].should eq "echo:hello"
        body["result"]["isError"].as_bool.should be_false
        # event_id 由 principal + JSON-RPC id 派生（契约 §9.2），跨 IPC 边界不丢。
        body["result"]["_meta"]["eventId"].as_s.should eq %(ext:"1")
      end
    end

    it "tools/list 取 gateway 注册表工具名" do
      with_gateway_ipc do |facade, _ipc, _server, _store|
        body = JSON.parse(facade.handle(
          %q({"jsonrpc":"2.0","id":"2","method":"tools/list"}), gateway_principal).body)
        names = body["result"]["tools"].as_a.map(&.["name"].as_s)
        names.should contain "echo"
      end
    end

    it "principal 白名单外工具在 Facade 层即拒，不落到 Executor" do
      with_gateway_ipc do |facade, _ipc, _server, _store|
        response = facade.handle(
          %q({"jsonrpc":"2.0","id":"3","method":"tools/call","params":{"name":"nope"}}), gateway_principal)
        response.status.should eq 403
        JSON.parse(response.body)["error"]["code"].as_i.should eq(-32_003)
      end
    end

    it "IPC token 不符时不静默降级：桥接返回错误结果" do
      with_gateway_ipc do |_facade, _ipc, server, _store|
        wrong = IpcExecutor.new("127.0.0.1", server.port, "bad-token")
        result = wrong.call("echo", JSON::Any.new({"q" => JSON::Any.new("x")} of String => JSON::Any),
          gateway_principal)
        result.ok.should be_false
        result.error.to_s.should contain "authenticated hello handshake"
      end
    end
  end
end
