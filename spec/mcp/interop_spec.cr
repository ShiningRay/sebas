require "spec"
require "http/server"
require "http/client"
require "json"
require "../../src/mcp/server/auth"
require "../../src/mcp/server/catalog"
require "../../src/mcp/server/facade"
require "../../src/mcp/server/http_handler"

include Sebas::Mcp::Server

# 互操作 spec（M8.3-WP9 #470）：按官方 client 的调用序列与帧形状验收
# 2025-06-18 / 2025-11-25 两个 Server 兼容版本；不触网、不依赖官方 SDK 二进制。
private def interop_principal : Principal
  Principal.new(id: "interop", agent_id: "main", account_id: "local", session_key: "s-interop",
    allowed_tools: ["echo"], allowed_resources: ["mem://doc.test"], allowed_prompts: ["greet"])
end

private def interop_facade : Facade
  executor = ->(_name : String, args : JSON::Any, _p : Principal) do
    Sebas::Tools::ToolResult.success("echo:#{args["q"]?.try(&.as_s?)}")
  end
  lister = ->(_p : Principal) do
    [ExposedTool.new("echo", "回显", JSON::Any.new({
      "type"       => JSON::Any.new("object"),
      "properties" => JSON::Any.new({"q" => JSON::Any.new({"type" => JSON::Any.new("string")})}),
      "required"   => JSON::Any.new([JSON::Any.new("q")]),
    } of String => JSON::Any))]
  end
  resources = ->(_p : Principal) { [ExposedResource.new("mem://doc.test", "Doc", "text/plain")] }
  reader = ->(uri : String, _p : Principal) do
    raise UnknownResource.new(uri) unless uri == "mem://doc.test"
    "interop body"
  end
  prompts = ->(_p : Principal) { [ExposedPrompt.new("greet", "问候模板")] }
  prompt_get = ->(name : String, _p : Principal) do
    raise UnknownPrompt.new(name) unless name == "greet"
    "greeting template"
  end
  Facade.new("sebas", "interop", executor, lister, resources, reader, prompts, prompt_get)
end

private def interop_call(facade : Facade, method : String, id : String = "r1",
                         params : Hash(String, JSON::Any)? = nil) : JSON::Any
  body = {"jsonrpc" => JSON::Any.new("2.0"), "id" => JSON::Any.new(id), "method" => JSON::Any.new(method)} of String => JSON::Any
  body["params"] = JSON::Any.new(params) if params
  JSON.parse(facade.handle(JSON::Any.new(body).to_json, interop_principal).body)
end

describe "MCP 互操作（Server 侧 2025-06-18/2025-11-25）" do
  it "initialize 返回协商版本、三项 capability 与 serverInfo" do
    body = interop_call(interop_facade, "initialize")
    result = body["result"]
    result["protocolVersion"].as_s.should be_a(String)
    ["tools", "resources", "prompts"].each do |cap|
      result["capabilities"][cap]?.should_not be_nil
    end
    result["serverInfo"]["name"].as_s.should eq "sebas"
    body["id"].as_s.should eq "r1"
  end

  it "tools/list 返回 name/description/inputSchema（含 required）" do
    tools = interop_call(interop_facade, "tools/list")["result"]["tools"].as_a
    tools.size.should eq 1
    tools[0]["inputSchema"]["required"][0].as_s.should eq "q"
  end

  it "tools/call 返回 content[] 文本、isError=false 与 _meta.eventId" do
    body = interop_call(interop_facade, "tools/call",
      params: {"name" => JSON::Any.new("echo"), "arguments" => JSON::Any.new({"q" => JSON::Any.new("x")})})
    result = body["result"]
    result["content"][0]["type"].as_s.should eq "text"
    result["content"][0]["text"].as_s.should eq "echo:x"
    result["isError"].as_bool.should be_false
    result["_meta"]["eventId"].as_s.should contain "interop"
  end

  it "resources/list 与 resources/read 遵循 read model" do
    list = interop_call(interop_facade, "resources/list")["result"]["resources"].as_a
    list[0]["uri"].as_s.should eq "mem://doc.test"
    read = interop_call(interop_facade, "resources/read", params: {"uri" => JSON::Any.new("mem://doc.test")})
    read["result"]["contents"][0]["text"].as_s.should eq "interop body"
  end

  it "prompts/get 只回模板内容，不执行、不扩大权限" do
    body = interop_call(interop_facade, "prompts/get", params: {"name" => JSON::Any.new("greet")})
    body["result"]["messages"][0]["content"]["text"].as_s.should eq "greeting template"
    body["result"]["description"].as_s.should contain "不可信"
  end

  it "官方 client 的错误路径：未知方法 -32601、未知资源 -32002" do
    interop_call(interop_facade, "nope")["error"]["code"].as_i.should eq -32601
    allowed = Principal.new(id: "interop", agent_id: "main", account_id: "local", session_key: "s-interop",
      allowed_resources: ["mem://nope.test"])
    body = {"jsonrpc" => JSON::Any.new("2.0"), "id" => JSON::Any.new("r2"),
            "method" => JSON::Any.new("resources/read"),
            "params" => JSON::Any.new({"uri" => JSON::Any.new("mem://nope.test")})} of String => JSON::Any
    JSON.parse(interop_facade.handle(JSON::Any.new(body).to_json, allowed).body)["error"]["code"].as_i.should eq -32002
  end

  it "未带 Bearer 的 HTTP 调用 401，带凭据可完成 initialize" do
    auth = TokenAuth.new({"interop-token" => interop_principal})
    server = ::HTTP::Server.new([HttpHandler.new(auth, interop_facade)])
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    base = "http://#{address}/mcp"
    body = %({"jsonrpc":"2.0","id":"h1","method":"initialize"})
    ::HTTP::Client.post(base, body: body).status_code.should eq 401
    response = ::HTTP::Client.post(base, body: body,
      headers: ::HTTP::Headers{"Authorization" => "Bearer interop-token"})
    response.status_code.should eq 200
    JSON.parse(response.body)["result"]["protocolVersion"].as_s.should be_a(String)
    server.close
  end
end
