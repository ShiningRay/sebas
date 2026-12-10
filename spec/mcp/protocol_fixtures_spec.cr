require "spec"
require "json"
require "../../src/mcp/protocol/version"

FIXTURE_ROOT  = File.join(__DIR__, "..", "fixtures", "mcp", "protocol")
FIXTURE_NAMES = %w[initialize_request initialize_result tools_list_result
  tools_call_request resources_list_result error_unknown_method]

private def load_fixture(version : String, name : String) : JSON::Any
  JSON.parse(File.read(File.join(FIXTURE_ROOT, version, "#{name}.json")))
end

describe "MCP 协议 fixture（M8.3-WP1）" do
  it "每个版本都提供 6 类样本，且都是 JSON-RPC 2.0 单帧" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      FIXTURE_NAMES.each do |name|
        frame = load_fixture(version, name)
        frame["jsonrpc"].as_s.should eq("2.0")
        (frame["id"]?.nil?).should be_false
      end
    end
  end

  it "initialize 请求版本与目录名一致，服务端在响应里回落" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      request = load_fixture(version, "initialize_request")
      request["params"]["protocolVersion"].as_s.should eq(version)
    end
    # 服务端只谈两版：旧客户端请求 2025-06-18 时被回落到 2025-11-25。
    load_fixture("2025-06-18", "initialize_result")["result"]["protocolVersion"].as_s.should eq("2025-11-25")
  end

  it "initialize 响应只谈服务端支持的版本" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      result = load_fixture(version, "initialize_result")
      Sebas::Mcp::Protocol::SERVER_VERSIONS.should contain(result["result"]["protocolVersion"].as_s)
    end
  end

  it "tools/call 引用的工具在 tools/list 里存在，inputSchema 拒绝额外字段" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      list = load_fixture(version, "tools_list_result")["result"]["tools"].as_a
      call = load_fixture(version, "tools_call_request")["params"]["name"].as_s
      tool = list.find { |entry| entry["name"].as_s == call }
      tool.should_not be_nil
      found = tool.as(JSON::Any)
      found["inputSchema"]["additionalProperties"].as_bool.should be_false
    end
  end

  it "未知方法用规范的 -32601 与 message 表示" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      error = load_fixture(version, "error_unknown_method")["error"]
      error["code"].as_i.should eq(-32601)
      error["message"].as_s.should_not be_empty
    end
  end

  it "ttlMs / cacheScope 只在 2026-07-28 的 resources/list 出现" do
    Sebas::Mcp::Protocol::SUPPORTED_VERSIONS.each do |version|
      result = load_fixture(version, "resources_list_result")["result"]
      if version == "2026-07-28"
        result["ttlMs"]?.should_not be_nil
        result["cacheScope"]?.should_not be_nil
      else
        result["ttlMs"]?.should be_nil
        result["cacheScope"]?.should be_nil
      end
    end
  end

  it "版本协商：白名单内原样返回，白名单外回落到最新版" do
    Sebas::Mcp::Protocol.negotiate("2025-11-25").should eq("2025-11-25")
    Sebas::Mcp::Protocol.negotiate("2025-06-18").should eq(Sebas::Mcp::Protocol::LATEST)
    Sebas::Mcp::Protocol.negotiate("1999-01-01").should eq(Sebas::Mcp::Protocol::LATEST)
    Sebas::Mcp::Protocol.known?("2025-06-18").should be_true
    Sebas::Mcp::Protocol.known?("1999-01-01").should be_false
  end
end
