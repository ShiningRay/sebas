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
                         idle_timeout : Time::Span = 0.seconds,
                         registry : Sebas::Platform::ProcessRegistry? = nil) : Sebas::Mcp::Client::StdioClient
  args = [mode]
  args << marker if marker
  spec = Sebas::Mcp::Client::ServerSpec.new(FakeServer.bin, args)
  Sebas::Mcp::Client::StdioClient.new(spec,
    call_timeout: 5.seconds, idle_timeout: idle_timeout, registry: registry)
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

  it "启动后登记为 idle，停止注销并落 terminated" do
    registry = Sebas::Platform::ProcessRegistry.new
    client = build_client("ok", registry: registry)
    client.start
    entries = registry.list
    entries.size.should eq(1)
    entry = entries.first
    entry.source.should eq("mcp:#{FakeServer.bin}")
    entry.owner_ref.should be_nil
    entry.command.should contain(FakeServer.bin)
    entry.state.should eq("running")
    entry.activity.should eq("idle")
    entry.pgid_or_job.should_not be_empty

    client.call_tool("echo", JSON.parse("{}"))
    registry.list.first.activity.should eq("idle")

    client.stop
    registry.list.should be_empty
    registry.finished_list.map(&.reason).should contain("terminated")
  ensure
    client.try(&.stop)
  end

  it "调用在途时登记为 busy，结束后回到 idle" do
    registry = Sebas::Platform::ProcessRegistry.new
    client = build_client("hang", registry: registry)
    client.start
    done = Channel(Bool).new(1)
    spawn do
      client.call_tool("echo", JSON.parse("{}"), 300.milliseconds)
    rescue
    ensure
      done.send(true)
    end
    wait_until(3.seconds) { registry.list.first?.try(&.activity) == "busy" }.should be_true
    done.receive
    wait_until(3.seconds) { registry.list.first?.try(&.activity) == "idle" }.should be_true
  ensure
    client.try(&.stop)
  end

  it "断线重连注销旧登记，新登记 id 不复用" do
    registry = Sebas::Platform::ProcessRegistry.new
    marker = File.join(Dir.tempdir, "mcp_registry_marker_#{Process.pid}_#{Random.rand(1_000_000)}")
    File.delete(marker) if File.exists?(marker)
    client = build_client("crash_once", marker, registry: registry)
    client.start
    old_id = registry.list.first.id

    expect_raises(Sebas::Mcp::Client::ConnectionError) do
      client.call_tool("echo", JSON.parse("{}"))
    end
    registry.list.should be_empty
    registry.finished_list.map(&.id).should contain(old_id)

    client.ensure_ready
    fresh = registry.list.first
    fresh.id.should_not eq(old_id)
    fresh.activity.should eq("idle")
  ensure
    client.try(&.stop)
    File.delete(marker) if marker && File.exists?(marker)
  end

  it "空闲超时回收连接" do
    client = build_client("ok", idle_timeout: 500.milliseconds)
    client.start
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Ready)
    wait_until(5.seconds) { client.state.degraded? }.should be_true
    client.ensure_ready
    client.state.should eq(Sebas::Mcp::Client::StdioClient::State::Ready)
  ensure
    client.try(&.stop)
  end
end
