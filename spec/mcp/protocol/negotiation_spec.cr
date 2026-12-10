require "spec"
require "json"
require "../../../src/mcp/protocol/negotiation"

alias Neg = Sebas::Mcp::Protocol::Negotiation

describe "MCP 版本协商（M8.3-WP2）" do
  it "服务端接受支持版本，旧客户端回落到兼容版本" do
    Neg.server_version("2026-07-28").should eq("2026-07-28")
    Neg.server_version("2025-11-25").should eq("2025-11-25")
    # 2025-06-18 是客户端可支持、服务端首版不支持的版本：回落到 2025-11-25。
    Neg.server_version("2025-06-18").should eq("2025-11-25")
  end

  it "未知版本返回结构化错误，不静默降级" do
    error = expect_raises(Sebas::Mcp::Protocol::Error) { Neg.server_version("2027-01-01") }
    error.code.should eq(Sebas::Mcp::Protocol::ErrorCode::INVALID_REQUEST)
    error.reason.should eq("unsupported_protocol_version")
    error.data.as(JSON::Any)["requested"].as_s.should eq("2027-01-01")
  end

  it "服务端 discover 只公布自己支持的版本" do
    Neg.server_versions.should eq(Sebas::Mcp::Protocol::SERVER_VERSIONS)
  end

  it "客户端在交集里挑最新版本；无交集返回 nil" do
    Neg.client_pick(["2025-11-25", "2026-07-28"]).should eq("2026-07-28")
    Neg.client_pick(["2025-11-25"]).should eq("2025-11-25")
    Neg.client_pick(["2024-01-01"]).should be_nil
    Neg.modern?(["2025-11-25"]).should be_true
    Neg.modern?(["2024-01-01"]).should be_false
  end

  it "客户端校验 initialize 响应版本" do
    Neg.client_accept("2025-06-18").should eq("2025-06-18")
    expect_raises(Sebas::Mcp::Protocol::Error) { Neg.client_accept("2099-01-01") }
  end
end
