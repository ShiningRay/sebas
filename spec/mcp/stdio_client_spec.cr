require "spec"
require "json"
require "../../src/mcp/client/stdio_client"

private class FakeServer
  @@bin : String?

  def self.bin : String
    @@bin ||= build
  end

  private def self.build : String
    bin = File.join(Dir.tempdir, "mcp_fake_server_#{Process.pid}")
    return bin if File.exists?(bin)
    source = File.expand_path("../support/mcp_fake_server.cr", __DIR__)
    output = IO::Memory.new
    status = Process.run("crystal", ["build", "--no-debug", "-o", bin, source],
      output: output, error: output)
    unless status.success?
      raise "编译假 MCP server 失败: #{output}"
    end
    bin
  end
end

private def build_client(mode : String, marker : String? = nil,
                         idle_timeout : Time::Span = 0.seconds) : Sebas::Mcp::Client::StdioClient
  args = [mode]
  args << marker if marker
  spec = Sebas::Mcp::Client::ServerSpec.new(FakeServer.bin, args)
  Sebas::Mcp::Client::StdioClient.new(spec,
    call_timeout: 5.seconds, idle_timeout: idle_timeout)
end

private def wait_until(timeout : Time::Span, &block : -> Bool) : Bool
  deadline = Time.monotonic + timeout
  while Time.monotonic < deadline
    return true if block.call
    sleep 50.milliseconds
  end
  block.call
end

describe Sebas::Mcp::Client::StdioClient do
  it "完成握手、发现并调用工具，停止后进程退出" do
    client = build_client("ok")
    client.start
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Ready)
    client.tools.map(&.name).should eq(["echo"])
    client.protocol_version.should eq("2025-11-25")

    result = client.call_tool("echo", JSON.parse(%({"x": 1})))
    result.is_error?.should be_false
    result.render_text.first.should contain("pong:echo")

    client.stop
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Stopped)
    client.stop # 幂等
  end

  it "stdout 出现非协议行即销毁连接并降级" do
    client = build_client("polluted")
    client.start
    expect_raises(Sebas::Mcp::Client::ConnectionError) do
      client.call_tool("echo", JSON.parse("{}"))
    end
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Degraded)
  ensure
    client.try(&.stop)
  end

  it "停止时回收 server 派生的孙进程" do
    client = build_client("grandchild")
    client.start
    result = client.call_tool("echo", JSON.parse("{}"))
    grandchild = result.render_text.first.strip.to_i
    grandchild.should be > 0

    client.stop
    wait_until(5.seconds) { !Process.exists?(grandchild) }.should be_true
  end

  it "进程退出后重连并重新发现能力" do
    marker = File.join(Dir.tempdir, "mcp_crash_marker_#{Process.pid}_#{Random.rand(1_000_000)}")
    File.delete(marker) if File.exists?(marker)
    client = build_client("crash_once", marker)
    client.start
    client.tools.map(&.name).should eq(["echo"])

    expect_raises(Sebas::Mcp::Client::ConnectionError) do
      client.call_tool("echo", JSON.parse("{}"))
    end
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Degraded)

    client.ensure_ready
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Ready)
    client.tools.map(&.name).should eq(["recovered"])
  ensure
    client.try(&.stop)
    File.delete(marker) if marker && File.exists?(marker)
  end

  it "空闲超时回收连接" do
    client = build_client("ok", idle_timeout: 500.milliseconds)
    client.start
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Ready)
    wait_until(5.seconds) { client.state.stopped? }.should be_true
  ensure
    client.try(&.stop)
  end
end
