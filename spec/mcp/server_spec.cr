require "spec"
require "http/server"
require "http/client"
require "json"
require "socket"
require "../../src/mcp/server/auth"
require "../../src/mcp/server/catalog"
require "../../src/mcp/server/facade"
require "../../src/mcp/server/http_handler"
require "../../src/mcp/server/ipc_executor"

include Sebas::Mcp::Server

private def build_principal(tools = ["echo"], resources = ["mem://a.test"], prompts = ["greet"]) : Principal
  Principal.new(id: "p1", agent_id: "main", account_id: "local", session_key: "s-1",
    allowed_tools: tools, allowed_resources: resources, allowed_prompts: prompts)
end

private def build_facade(calls : Array(String)) : Facade
  executor = ->(name : String, args : JSON::Any, principal : Principal) do
    calls << "#{principal.id}:#{name}"
    Sebas::Tools::ToolResult.success("echo:#{args["q"]?.try(&.as_s?)}")
  end
  lister = ->(_p : Principal) do
    [ExposedTool.new("echo", "回显", JSON::Any.new({"type" => JSON::Any.new("object")} of String => JSON::Any))]
  end
  resources = ->(_p : Principal) { [ExposedResource.new("mem://a.test", "A")] }
  reader = ->(uri : String, _p : Principal) do
    raise UnknownResource.new(uri) unless uri == "mem://a.test"
    "body-a"
  end
  prompts = ->(_p : Principal) { [ExposedPrompt.new("greet", "问候")] }
  prompt_get = ->(name : String, _p : Principal) do
    raise UnknownPrompt.new(name) unless name == "greet"
    "hello template"
  end
  Facade.new("sebas", "test", executor, lister, resources, reader, prompts, prompt_get)
end

private def rpc(method : String, id : String = "1", params : Hash(String, JSON::Any)? = nil) : String
  body = {"jsonrpc" => JSON::Any.new("2.0"), "id" => JSON::Any.new(id), "method" => JSON::Any.new(method)} of String => JSON::Any
  body["params"] = JSON::Any.new(params) if params
  JSON::Any.new(body).to_json
end

describe "MCP server facade" do
  it "TokenAuth 接受 Bearer、拒绝未知与缺失" do
    auth = TokenAuth.new({"secret" => build_principal})
    auth.authenticate("Bearer secret").should_not be_nil
    auth.authenticate("Bearer nope").should be_nil
    auth.authenticate(nil).should be_nil
    auth.authenticate("Basic secret").should be_nil
  end

  it "通知（无 id）返回 202 且无响应体" do
    facade = build_facade([] of String)
    response = facade.handle(%q({"jsonrpc":"2.0","method":"notifications/initialized"}), build_principal)
    response.status.should eq 202
    response.body.should eq ""
  end

  it "缺 method 的帧仍按 Invalid Request 拒绝" do
    response = build_facade([] of String).handle(%q({"jsonrpc":"2.0","id":"9"}), build_principal)
    response.status.should eq 400
    JSON.parse(response.body)["error"]["code"].as_i.should eq(-32600)
  end

  it "tools/list 只暴露 principal 白名单内工具" do
    facade = build_facade([] of String)
    body = facade.handle(rpc("tools/list"), build_principal(tools: [] of String)).body
    JSON.parse(body)["result"]["tools"].as_a.should be_empty

    body = facade.handle(rpc("tools/list"), build_principal).body
    tools = JSON.parse(body)["result"]["tools"].as_a
    tools.size.should eq 1
    tools[0]["name"].should eq "echo"
  end

  it "tools/call 未授权 403 且不调用 executor" do
    calls = [] of String
    response = build_facade(calls).handle(
      rpc("tools/call", params: {"name" => JSON::Any.new("echo")}), build_principal(tools: [] of String))
    response.status.should eq 403
    calls.should be_empty
  end

  it "tools/call 经 executor 执行并返回 content" do
    calls = [] of String
    response = build_facade(calls).handle(
      rpc("tools/call", params: {"name" => JSON::Any.new("echo"), "arguments" => JSON::Any.new({"q" => JSON::Any.new("hi")})}),
      build_principal)
    response.status.should eq 200
    body = JSON.parse(response.body)
    body["result"]["content"][0]["text"].should eq "echo:hi"
    body["result"]["isError"].as_bool.should be_false
    calls.should eq ["p1:echo"]
  end

  it "未知方法返回 -32601" do
    response = build_facade([] of String).handle(rpc("nope"), build_principal)
    JSON.parse(response.body)["error"]["code"].should eq -32601
  end

  it "resources/read 未知资源 -32002，已知资源返回正文" do
    facade = build_facade([] of String)
    unknown = facade.handle(rpc("resources/read", params: {"uri" => JSON::Any.new("mem://zzz.test")}),
      build_principal(resources: ["mem://a.test", "mem://zzz.test"]))
    JSON.parse(unknown.body)["error"]["code"].should eq -32002
    ok = facade.handle(rpc("resources/read", params: {"uri" => JSON::Any.new("mem://a.test")}), build_principal)
    JSON.parse(ok.body)["result"]["contents"][0]["text"].should eq "body-a"
  end

  it "prompts/get 只返回模板内容并标注不执行" do
    body = JSON.parse(build_facade([] of String).handle(
      rpc("prompts/get", params: {"name" => JSON::Any.new("greet")}), build_principal).body)
    body["result"]["messages"][0]["content"]["text"].should eq "hello template"
    body["result"]["description"].as_s.should contain "不可信"
  end
end

describe "MCP /mcp HTTP 路由" do
  it "无凭据 401、带凭据 200、非 POST 405、其它路径 404" do
    auth = TokenAuth.new({"secret" => build_principal})
    server = ::HTTP::Server.new([HttpHandler.new(auth, build_facade([] of String))])
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    base = "http://#{address}"

    ::HTTP::Client.get("#{base}/mcp").status_code.should eq 405
    ::HTTP::Client.post("#{base}/mcp", body: rpc("tools/list")).status_code.should eq 401
    ::HTTP::Client.post("#{base}/other", body: rpc("tools/list")).status_code.should eq 404

    response = ::HTTP::Client.post("#{base}/mcp", body: rpc("tools/list"),
      headers: ::HTTP::Headers{"Authorization" => "Bearer secret"})
    response.status_code.should eq 200
    JSON.parse(response.body)["result"]["tools"].as_a.size.should eq 1
    server.close
  end
end

describe "MCP IPC 薄桥" do
  it "握手后把 tools/call 转给 gateway 并取回结果" do
    server = TCPServer.new("127.0.0.1", 0)
    port = server.local_address.port
    spawn do
      client = server.accept
      client.gets('\n') # hello
      client << %({"type":"hello_ack","protocol":"sebas.ipc","version":1,"caps":[]}\n)
      frame = JSON.parse(client.gets('\n') || "{}")
      id = frame["id"].as_s
      client << %({"type":"response","id":"#{id}","ok":true,"payload":{"ok":true,"output":"bridged","error":null}}\n)
      client.close
    end
    executor = IpcExecutor.new("127.0.0.1", port, nil)
    result = executor.call("echo", JSON::Any.new({} of String => JSON::Any), build_principal)
    result.ok.should be_true
    result.output.should eq "bridged"
    server.close
  end
end
