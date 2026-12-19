require "spec"
require "json"
require "../../../src/mcp/protocol/types"

private def types_any(json : String) : JSON::Any
  JSON.parse(json)
end

private def tool_json(name : String = "echo", extra : String = "") : String
  %({"name":"#{name}","description":"回显",) +
    %("inputSchema":{"type":"object","properties":{"text":{"type":"string"}},) +
    %("required":["text"],"additionalProperties":false}#{extra}})
end

describe "MCP 类型（M8.3-WP2）" do
  it "解析工具并按闭集拒绝未知字段与非法名字" do
    tool = Sebas::Mcp::Protocol::Types::Tool.parse(types_any(tool_json))
    tool.name.should eq("echo")
    tool.prompt_description.should eq("回显")

    expect_raises(Sebas::Mcp::Protocol::Error, /未知字段/) do
      Sebas::Mcp::Protocol::Types::Tool.parse(types_any(tool_json(extra: %(,"x":1))))
    end
    expect_raises(Sebas::Mcp::Protocol::Error, /稳定标识/) do
      Sebas::Mcp::Protocol::Types::Tool.parse(types_any(tool_json(name: "bad name")))
    end
    expect_raises(Sebas::Mcp::Protocol::Error, /不支持/) do
      Sebas::Mcp::Protocol::Types::Tool.parse(types_any(
        %({"name":"x","inputSchema":{"$ref":"#/y"}})))
    end
  end

  it "列表信封：ttlMs/cacheScope 只允许出现在 2026-07-28" do
    raw = types_any(%({"items":[{"uri":"file://a.test","name":"a.test"}],"ttlMs":60000,"cacheScope":"public"}))
    latest = Sebas::Mcp::Protocol::Types::ListEnvelope.parse(
      raw, Sebas::Mcp::Protocol::LATEST)
    latest.ttl_ms.should eq(60_000_i64)
    latest.cache_scope.should eq("public")

    expect_raises(Sebas::Mcp::Protocol::Error, /不得出现/) do
      Sebas::Mcp::Protocol::Types::ListEnvelope.parse(raw, "2025-11-25")
    end
  end

  it "工具与资源列表项解析" do
    tool = Sebas::Mcp::Protocol::Types::Tool.parse(types_any(tool_json))
    tool.to_json_object.keys.sort!.should eq(%w[description inputSchema name])

    resource = Sebas::Mcp::Protocol::Types::Resource.parse(
      types_any(%({"uri":"file:///a.txt","name":"a.test","mimeType":"text/plain"})))
    resource.mime_type.should eq("text/plain")
  end

  it "内容块：文本合并，二进制只给摘要" do
    payload = %({"content":[{"type":"text","text":"hello"},) +
              %({"type":"image","mimeType":"image/png","data":"AAAA"}]})
    result = Sebas::Mcp::Protocol::Types::CallToolResult.parse(types_any(payload))
    text, truncated = result.render_text
    text.should contain("hello")
    text.should contain("image image/png")
    truncated.should be_false

    text, truncated = result.render_text(max_bytes: 20_i64)
    text.bytesize.should be <= 20
    truncated.should be_true
  end

  it "initialize 参数：未知版本结构化报错，合法版本带 clientInfo" do
    params = Sebas::Mcp::Protocol::Types::InitializeParams.parse(types_any(
      %({"protocolVersion":"2026-07-28",) +
      %("capabilities":{"roots":{"listChanged":true}},) +
      %("clientInfo":{"name":"sebas-fixture","version":"0.1.0"}})))
    params.protocol_version.should eq("2026-07-28")
    params.client_info.name.should eq("sebas-fixture")

    error = expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol::Types::InitializeParams.parse(types_any(
        %({"protocolVersion":"2027-01-01","clientInfo":{"name":"x","version":"1"}})))
    end
    error.reason.should eq("unsupported_protocol_version")
  end

  it "server/discover 结果解析与错误" do
    discover = Sebas::Mcp::Protocol::Types::DiscoverResult.parse(types_any(
      %({"protocolVersions":["2026-07-28","2025-11-25"],) +
      %("serverInfo":{"name":"s","version":"1.0"},"capabilities":{"tools":{}}})))
    discover.protocol_versions.size.should eq(2)
    discover.server_info.name.should eq("s")

    expect_raises(Sebas::Mcp::Protocol::Error, /serverInfo/) do
      Sebas::Mcp::Protocol::Types::DiscoverResult.parse(types_any(
        %({"protocolVersions":["2026-07-28"]})))
    end
  end
end
