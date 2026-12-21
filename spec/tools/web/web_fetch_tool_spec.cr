require "spec"
require "http/server"
require "../../../src/tools/web/web_fetch_tool"
require "../../../src/platform/store/store"

# `web.fetch` 工具面用例（M7.6-WP2 #482；契约 web-search-fetch.md §6.3、§11）。
#
# 覆盖参数校验、输出外壳（不可信标记 + 元数据块）与失败码透出；抓取本身
# 由 fetcher_spec 覆盖，这里只用一个最小的 HTTP 桩把整条链路跑通一次。
class ToolFetchStub
  @fiber : Fiber

  def initialize(@status : Int32, @content_type : String, @body : String)
    @server = HTTP::Server.new do |context|
      context.response.status_code = @status
      context.response.content_type = @content_type
      context.response.print(@body)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    @fiber = spawn { @server.listen }
    while !@server.listening?
      Fiber.yield
    end
  end

  def port : Int32
    @address.port
  end

  def stop : Nil
    @server.close
  end
end

def tool_fetcher(port : Int32) : Sebas::Tools::Web::Fetcher
  config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
    fetch:
      enabled: true
      allowed_hosts: [example.test]
    YAML
  guard = Sebas::Tools::Web::TransportGuard.new(config.fetch) do |_host, _port|
    [Socket::IPAddress.new("93.184.216.34", port)]
  end
  opener = Sebas::Tools::Web::Fetcher::Opener.new { |_target| TCPSocket.new("127.0.0.1", port) }
  Sebas::Tools::Web::Fetcher.new(config, guard: guard, opener: opener)
end

def tool_context(store : Sebas::Platform::Store::Store) : Sebas::Tools::ToolContext
  Sebas::Tools::ToolContext.new(
    session_key: "agent:main:local:tui:operator",
    account_id: "local",
    event_id: "evt-test",
    store: store)
end

def tool_store : Sebas::Platform::Store::Store
  dir = ::Dir.tempdir
  ::Sebas::Platform::Store::Store.new(::File.join(dir, "web-fetch-#{::Random::Secure.hex(6)}.db"))
end

describe Sebas::Tools::Web::WebFetchTool do
  it "工具名、只读副作用与重放语义" do
    stub = ToolFetchStub.new(200, "text/html", "<html><body><p>x</p></body></html>")
    begin
      tool = Sebas::Tools::Web::WebFetchTool.new(tool_fetcher(stub.port))
      tool.name.should eq("web.fetch")
      tool.side_effect.read_only?.should be_true
      tool.replay.safe?.should be_true
    ensure
      stub.stop
    end
  end

  it "成功时输出带不可信标记与元数据" do
    stub = ToolFetchStub.new(200, "text/html",
      "<html><head><title>标题</title></head><body><article><p>正文一段</p></article></body></html>")
    begin
      store = tool_store
      tool = Sebas::Tools::Web::WebFetchTool.new(tool_fetcher(stub.port))
      result = tool.run(::JSON.parse(%({"url": "http://example.test/a"})), tool_context(store))
      result.ok?.should be_true
      result.output.should contain("[UNTRUSTED_WEB_FETCH url=http://example.test/a]")
      result.output.should contain("[/UNTRUSTED_WEB_FETCH]")
      result.output.should contain("\"final_url\":\"http://example.test/a\"")
      result.output.should contain("正文一段")
    ensure
      stub.stop
    end
  end

  it "url 缺失或空白返回 invalid_argument" do
    stub = ToolFetchStub.new(200, "text/plain", "x")
    begin
      store = tool_store
      tool = Sebas::Tools::Web::WebFetchTool.new(tool_fetcher(stub.port))
      [%({"url": ""}), %({})].each do |payload|
        result = tool.run(::JSON.parse(payload), tool_context(store))
        result.ok?.should be_false
        (result.error || "").should contain("invalid_argument")
      end
    ensure
      stub.stop
    end
  end

  it "max_chars 非整数或越界返回 invalid_argument" do
    stub = ToolFetchStub.new(200, "text/plain", "x")
    begin
      store = tool_store
      tool = Sebas::Tools::Web::WebFetchTool.new(tool_fetcher(stub.port))
      [%({"url": "http://example.test/x", "max_chars": 1.5}),
       %({"url": "http://example.test/x", "max_chars": 0}),
       %({"url": "http://example.test/x", "max_chars": 999999})].each do |payload|
        result = tool.run(::JSON.parse(payload), tool_context(store))
        result.ok?.should be_false
        (result.error || "").should contain("invalid_argument")
      end
    ensure
      stub.stop
    end
  end

  it "抓取失败码原样透出（私网目标 blocked_address）" do
    stub = ToolFetchStub.new(200, "text/plain", "x")
    begin
      config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
        fetch:
          enabled: true
        YAML
      guard = Sebas::Tools::Web::TransportGuard.new(config.fetch) do |_host, _port|
        [Socket::IPAddress.new("127.0.0.1", stub.port)]
      end
      store = tool_store
      fetcher = Sebas::Tools::Web::Fetcher.new(config, guard: guard)
      result = Sebas::Tools::Web::WebFetchTool.new(fetcher)
        .run(::JSON.parse(%({"url": "http://internal.test/x"})), tool_context(store))
      result.ok?.should be_false
      (result.error || "").should contain("blocked_address")
    ensure
      stub.stop
    end
  end
end
