require "spec"
require "json"
require "../../../src/mcp/protocol/frame"

private def frame_error(text : String) : Sebas::Mcp::Protocol::Error
  Sebas::Mcp::Protocol.parse_frame(text)
  raise "应当失败"
rescue ex : Sebas::Mcp::Protocol::Error
  ex
end

private def request_frame(id : String = "1") : String
  %({"jsonrpc":"2.0","id":#{id},"method":"tools/list","params":{}})
end

describe "MCP JSON-RPC 帧（M8.3-WP2）" do
  it "解析请求、通知与响应" do
    request = Sebas::Mcp::Protocol.parse_frame(request_frame)
    request.request?.should be_true
    request.method.should eq("tools/list")
    request.id_number.should eq(1_i64)

    notification = Sebas::Mcp::Protocol.parse_frame(
      %({"jsonrpc":"2.0","method":"notifications/initialized"}))
    notification.notification?.should be_true
    notification.id.should be_nil

    response = Sebas::Mcp::Protocol.parse_frame(
      %({"jsonrpc":"2.0","id":2,"result":{"tools":[]}}))
    response.response?.should be_true
    response.result.as(JSON::Any)["tools"].as_a.should be_empty
  end

  it "拒绝未知字段、错误 jsonrpc 与非法 id" do
    frame_error(%({"jsonrpc":"2.0","id":1,"method":"x","extra":1})).reason
      .should eq("invalid_request")
    frame_error(%({"jsonrpc":"1.0","id":1,"method":"x"})).reason.should eq("invalid_request")
    frame_error(%({"jsonrpc":"2.0","id":1.5,"method":"x"})).reason.should eq("invalid_request")
    frame_error(%({"jsonrpc":"2.0","id":null,"method":"x"})).reason.should eq("invalid_request")
    frame_error(%({"jsonrpc":"2.0","id":1,"method":"x","params":1})).reason
      .should eq("invalid_request")
  end

  it "拒绝同时有 result 与 error、以及裸响应" do
    frame_error(%({"jsonrpc":"2.0","id":1,"result":{},"error":{"code":-1,"message":"x"}}))
      .reason.should eq("invalid_request")
    frame_error(%({"jsonrpc":"2.0","id":1})).reason.should eq("invalid_request")
  end

  it "错误对象字段闭集与类型校验" do
    error = frame_error(%({"jsonrpc":"2.0","id":1,"error":{"code":"x","message":"m"}}))
    error.reason.should eq("invalid_request")
    frame_error(%({"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"m","extra":1}}))
      .reason.should eq("invalid_request")

    parsed = Sebas::Mcp::Protocol.parse_frame(
      %({"jsonrpc":"2.0","id":9,"error":{"code":-32601,"message":"Method not found"}}))
    parsed.error.as(Sebas::Mcp::Protocol::ErrorObject).code.should eq(-32601)
  end

  it "非法 JSON 映射为 parse_error" do
    frame_error("{not json").reason.should eq("parse_error")
  end

  it "单帧与总量预算超限即失败" do
    too_big = expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol.parse_frame(
        %({"jsonrpc":"2.0","id":1,"method":"abcdef"}),
        Sebas::Mcp::Protocol::FrameBudget.new(max_total: 4_096_i64, max_frame: 32_i64))
    end
    too_big.message.to_s.should contain("frame_bytes")

    budget = Sebas::Mcp::Protocol::FrameBudget.new(max_total: 60_i64, max_frame: 40_i64)
    Sebas::Mcp::Protocol.parse_frame(%({"jsonrpc":"2.0","id":1,"method":"x"}), budget)
    total = expect_raises(Sebas::Mcp::Protocol::Error) do
      Sebas::Mcp::Protocol.parse_frame(%({"jsonrpc":"2.0","id":2,"method":"y"}), budget)
    end
    total.message.to_s.should contain("total_bytes")
  end

  it "序列化保持字段闭集并带 jsonrpc" do
    frame = Sebas::Mcp::Protocol.parse_frame(request_frame)
    object = frame.to_json_object
    object.keys.sort!.should eq(%w[id jsonrpc method params])
    object["jsonrpc"].as_s.should eq("2.0")
  end
end
