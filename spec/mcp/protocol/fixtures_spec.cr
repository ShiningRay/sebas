require "spec"
require "json"
require "../../../src/mcp/protocol/frame"
require "../../../src/mcp/protocol/types"

PROTOCOL_FIXTURES = File.join(__DIR__, "..", "..", "fixtures", "mcp", "protocol")

private def fixture(version : String, name : String) : JSON::Any
  JSON.parse(File.read(File.join(PROTOCOL_FIXTURES, version, "#{name}.json")))
end

describe "MCP 协议 fixture 全量过一遍协议层（M8.3-WP2）" do
  versions = Sebas::Mcp::Protocol::SUPPORTED_VERSIONS
  names = %w[initialize_request initialize_result tools_list_result
    tools_call_request resources_list_result error_unknown_method]

  it "18 份样本都能被帧解析器接受，且分类正确" do
    versions.each do |version|
      names.each do |name|
        message = Sebas::Mcp::Protocol.parse_frame(fixture(version, name).to_json)
        case name
        when "initialize_request", "tools_call_request"
          message.request?.should be_true
        when "error_unknown_method"
          message.response?.should be_true
          message.error.as(Sebas::Mcp::Protocol::ErrorObject).code.should eq(-32601)
        else
          message.response?.should be_true
          message.result.should_not be_nil
        end
      end
    end
  end

  it "initialize 请求参数按版本校验；未知版本被结构化拒绝" do
    versions.each do |version|
      params = Sebas::Mcp::Protocol::Types::InitializeParams.parse(
        fixture(version, "initialize_request")["params"])
      params.protocol_version.should eq(version)
    end

    error = expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol::Types::InitializeParams.parse(JSON.parse(
        %({"protocolVersion":"2099-01-01","clientInfo":{"name":"x","version":"1"}})))
    end
    error.reason.should eq("unsupported_protocol_version")
  end

  it "tools/list 结果里的工具能被类型层解析，schema 走受限子集" do
    versions.each do |version|
      result = fixture(version, "tools_list_result")["result"]
      envelope = Sebas::Mcp::Protocol::Types::ListEnvelope.parse(result, version,
        what: "tools/list", items_key: "tools")
      envelope.items.size.should eq(1)

      tool = Sebas::Mcp::Protocol::Types::Tool.parse(envelope.items.first)
      tool.name.should eq("echo")
      Sebas::Mcp::Protocol::Schema.validate(tool.input_schema,
        JSON.parse(%({"text":"hi"})))
    end
  end

  it "resources/list 的 ttlMs 与 cacheScope 只在 2026-07-28 被接受" do
    result = fixture("2026-07-28", "resources_list_result")["result"]
    latest = Sebas::Mcp::Protocol::Types::ListEnvelope.parse(result, "2026-07-28",
      what: "resources/list", items_key: "resources")
    latest.ttl_ms.should eq(60_000_i64)
    latest.cache_scope.should eq("public")

    expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol::Types::ListEnvelope.parse(result, "2025-11-25",
        what: "resources/list", items_key: "resources")
    end
  end

  it "tools/call 参数经 schema 校验后才发出" do
    call = fixture("2026-07-28", "tools_call_request")["params"]
    tool = Sebas::Mcp::Protocol::Types::Tool.parse(
      fixture("2026-07-28", "tools_list_result")["result"]["tools"][0])

    Sebas::Mcp::Protocol::Schema.validate(tool.input_schema, call["arguments"])

    expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol::Schema.validate(tool.input_schema,
        JSON.parse(%({"text":"hi","surprise":true})))
    end
  end
end
