require "spec"
require "http/client"
require "http/server"
require "file_utils"
require "../../../src/platform/config/loader"
require "../../../src/platform/cli/gateway_mcp_face"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/keys/vault"
require "../../../src/platform/store/store"
require "../../../src/tools/registry"

private class FakeGatewayTool < Sebas::Tools::Tool
  def initialize(name : String = "memory.search")
    super(name, "假工具", Sebas::Tools::ReplaySemantics::Safe, Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("ran:#{args["q"]?}")
  end
end

private def mcp_face_server_yaml(enabled = true, token_ref = "mcp/gateway/token",
                                 tools = "[memory.search]", path = "/mcp") : String
  <<-YAML
    enabled: #{enabled}
    transport: streamable-http
    http_path: #{path}
    auth:
      mode: token
      token_ref: #{token_ref}
    expose:
      tools: #{tools}
    YAML
end

private def build_face_env(enabled = true, with_token = true, path = "/mcp")
  dir = Path.new(Dir.tempdir) / "mcpface-#{Random.rand(1_000_000)}"
  FileUtils.mkdir_p(dir)
  vault = Sebas::Platform::Keys::EncryptedFileVault.open(dir / "secrets.vault", nil)
  vault.set("mcp", "gateway", "token", "s3cret-token") if with_token
  store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
  registry = Sebas::Tools::Registry.new
  registry.register(FakeGatewayTool.new)
  config = Sebas::Platform::Config::McpServerConfig.from_yaml(mcp_face_server_yaml(enabled, path: path))
  runner = Sebas::Platform::CLI::GatewayMcpFace::ToolRunner.new do |name, args, _ctx|
    Sebas::Tools::ToolResult.success("ok:#{name}:#{args["q"]?}")
  end
  handler = Sebas::Platform::CLI::GatewayMcpFace.build(config, registry, store, vault, runner)
  {handler, store, config}
end

private def rpc(method : String, id : Int32? = 1, params = {} of String => JSON::Any) : String
  body = {"jsonrpc" => JSON::Any.new("2.0"), "method" => JSON::Any.new(method)}
  body["id"] = JSON::Any.new(id.to_i64) if id
  body["params"] = JSON::Any.new(params) unless params.empty?
  JSON::Any.new(body).to_json
end

describe "GatewayMcpFace" do
  it "未启用或 vault 无 token 时不挂载" do
    handler, _store, _cfg = build_face_env(enabled: false)
    handler.should be_nil
    handler2, _s2, _c2 = build_face_env(with_token: false)
    handler2.should be_nil
  end

  it "挂载后：无凭据 401、有凭据 200、通知 202、tools/list 按 expose 过滤、tools/call 走 runner" do
    handler, _store, _cfg = build_face_env
    handler.should_not be_nil
    server = ::HTTP::Server.new([handler.as(::Sebas::Mcp::Server::HttpHandler)])
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    base = "http://#{address}"

    ::HTTP::Client.post("#{base}/mcp", body: rpc("initialize")).status_code.should eq 401

    init = ::HTTP::Client.post("#{base}/mcp", body: rpc("initialize"),
      headers: ::HTTP::Headers{"Authorization" => "Bearer s3cret-token"})
    init.status_code.should eq 200
    JSON.parse(init.body)["result"]["serverInfo"]["name"].should eq "sebas"

    note = ::HTTP::Client.post("#{base}/mcp", body: rpc("notifications/initialized", id: nil),
      headers: ::HTTP::Headers{"Authorization" => "Bearer s3cret-token"})
    note.status_code.should eq 202

    listed = ::HTTP::Client.post("#{base}/mcp", body: rpc("tools/list"),
      headers: ::HTTP::Headers{"Authorization" => "Bearer s3cret-token"})
    tools = JSON.parse(listed.body)["result"]["tools"].as_a
    tools.map(&.["name"].as_s).should eq ["memory.search"]

    called = ::HTTP::Client.post("#{base}/mcp",
      body: rpc("tools/call", params: {"name"      => JSON::Any.new("memory.search"),
                                       "arguments" => JSON::Any.new({"q" => JSON::Any.new("x")})}),
      headers: ::HTTP::Headers{"Authorization" => "Bearer s3cret-token"})
    JSON.parse(called.body)["result"]["content"][0]["text"].should eq "ok:memory.search:x"

    server.close
  end

  it "路径不符 404（handler 自身口径）" do
    handler, _store, _cfg = build_face_env(path: "/other")
    server = ::HTTP::Server.new([handler.as(::Sebas::Mcp::Server::HttpHandler)])
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    ::HTTP::Client.post("http://#{address}/mcp", body: rpc("initialize"),
      headers: ::HTTP::Headers{"Authorization" => "Bearer s3cret-token"}).status_code.should eq 404
    server.close
  end
end

private def validate_mcp_config(yaml : String) : Array(String)
  config = Sebas::Platform::Config::Config.from_yaml(yaml)
  Sebas::Platform::Config::Loader.validate(config)
end

describe "MCP 服务端配置校验" do
  it "缺省关闭且不产生错误" do
    validate_mcp_config("{}").any?(&.includes?("mcp.")).should be_false
  end

  it "enabled 时 transport/path/auth/expose 非法逐条报错" do
    yaml = <<-YAML # ameba:disable Style/MultilineStringLiteral
      mcp:
        server:
          enabled: true
          transport: stdio
          http_path: mcp
          auth:
            mode: basic
          expose: {}
      YAML
    errors = validate_mcp_config(yaml)
    errors.any?(&.includes?("transport")).should be_true
    errors.any?(&.includes?("http_path")).should be_true
    errors.any?(&.includes?("auth.mode")).should be_true
    errors.any?(&.includes?("token_ref")).should be_true
    errors.any?(&.includes?("expose")).should be_true
  end

  it "合法配置通过" do
    yaml = <<-YAML # ameba:disable Style/MultilineStringLiteral
      mcp:
        server:
          enabled: true
          http_path: /mcp
          auth:
            mode: token
            token_ref: mcp/gateway/token
          expose:
            tools: [memory.search]
      YAML
    validate_mcp_config(yaml).any?(&.includes?("mcp.")).should be_false
  end
end
