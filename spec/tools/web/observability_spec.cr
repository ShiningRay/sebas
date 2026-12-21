require "spec"
require "http/server"
require "log/memory_backend"
require "../../../src/tools/web/web_fetch_tool"
require "../../../src/tools/executor"
require "../../../src/channels/registry"
require "../../../src/tools/web/web_search_tool"
require "../../../src/platform/store/store"

# 可观测性用例（M7.6-WP4 #484；契约 web-search-fetch.md §13）。
#
# 钉两件事：该记的字段都在；不该记的（搜索词、URL 的 path/query、正文）一个
# 都不在。日志是隐私口子，只用断言证明，不靠人读。
class ObservabilityHttpStub
  @address : Socket::IPAddress

  def initialize(@status : Int32, @content_type : String, @body : String)
    @server = HTTP::Server.new do |context|
      context.response.status_code = @status
      context.response.content_type = @content_type
      context.response.print(@body)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    spawn do
      @server.listen
    rescue
      # 关闭后 listen 会抛，收尾阶段忽略
    end
  end

  def port : Int32
    @address.port
  end

  def stop : Nil
    @server.close
  end
end

class ObservabilitySearchProvider < Sebas::Tools::Web::Search::Provider
  def id : String
    "searxng"
  end

  def fingerprint : String
    "searxng|http://127.0.0.1:8080|general|zh-CN"
  end

  def search(query : Sebas::Tools::Web::Search::SearchQuery) : Sebas::Tools::Web::Search::NormalizedSearchResult
    Sebas::Tools::Web::Search::NormalizedSearchResult.new(
      [Sebas::Tools::Web::Search::SearchResult.new("title", "https://example.com/a", "snippet", "engine")]
    )
  end
end

# 用 Log.setup 重设绑定（不是 Log.builder.bind）：默认启动时那条 "*" 绑定
# 排在最前，后加的源绑定永远轮不到——只 bind 会让用例拿到空日志还自洽。
# 源绑定必须在前，第一个匹配优先。
def observability_backend : Log::MemoryBackend
  backend = Log::MemoryBackend.new
  Log.setup do |config|
    config.bind "sebas.tools.web.*", :debug, backend
    config.bind "*", :error, Log::IOBackend.new
  end
  backend
end

def observability_fetcher(port : Int32) : Sebas::Tools::Web::Fetcher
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

def observability_context : Sebas::Tools::ToolContext
  dir = ::Dir.tempdir
  store = Sebas::Platform::Store::Store.new(::File.join(dir, "web-obs-#{::Random::Secure.hex(6)}.db"))
  Sebas::Tools::ToolContext.new(
    session_key: "agent:main:local:tui:operator",
    account_id: "local",
    event_id: "evt-obs",
    store: store)
end

describe "web 工具日志（M7.6-WP4 #484）" do
  # 这些用例用 Log.setup 重设全局绑定；逐例还原，避免后续用例的日志泄漏到 CI。
  after_each do
    Log.setup_from_env(default_level: :none)
  end

  it "logs host/status/bytes/flags for a fetch without leaking path or query" do
    backend = observability_backend
    backend.entries.clear
    stub = ObservabilityHttpStub.new(200, "text/html", "<html><body><p>hello world</p></body></html>")
    fetcher = observability_fetcher(stub.port)
    begin
      fetcher.fetch("https://example.test/secret-path?token=abc123")
    ensure
      stub.stop
    end

    line = backend.entries.map(&.message.to_s).join("\n")
    line.should contain("web.fetch host=example.test")
    line.should contain("status=200")
    line.should contain("bytes=")
    line.should contain("source_truncated=false")
    line.should contain("truncated=false")
    line.should contain("cached=false")
    line.should_not contain("secret-path")
    line.should_not contain("token=abc123")
    line.should_not contain("hello world") # 正文不入日志
  end

  it "logs a fetch failure with the short code only" do
    backend = observability_backend
    backend.entries.clear
    # 用默认 guard（不注入 resolver）：环回字面量必须被判私网
    config = Sebas::Tools::Web::Config.from_yaml("fetch:\n  enabled: true\n")
    fetcher = Sebas::Tools::Web::Fetcher.new(config)
    expect_raises(Sebas::Tools::Web::FetchError) do
      fetcher.fetch("http://127.0.0.1:8080/private?q=x")
    end

    line = backend.entries.map(&.message.to_s).join("\n")
    line.should contain("web.fetch host=127.0.0.1")
    line.should contain("status=blocked_address")
    line.should_not contain("/private")
    line.should_not contain("q=x")
  end

  it "logs provider/status/elapsed/results for a search without leaking the query" do
    backend = observability_backend
    backend.entries.clear
    config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      YAML
    tool = Sebas::Tools::Web::WebSearchTool.new(ObservabilitySearchProvider.new, config,
      Sebas::Tools::Web::SearchCache.new(config.cache))
    tool.run(JSON.parse(%({"query":"top-secret-terms","count":1})), observability_context)

    line = backend.entries.map(&.message.to_s).join("\n")
    line.should contain("web.search provider=searxng")
    line.should contain("status=ok")
    line.should contain("elapsed_ms=")
    line.should contain("results=1")
    line.should_not contain("top-secret-terms")
  end

  # 阻断项回归（阶段一核验）：工具自己的日志干净不代表调用链干净——Executor
  # 的 args= 行会把参数原样打出来，所以必须在这一层断言 url 被脱敏。
  it "redacts the fetch url in the executor args log line" do
    backend = Log::MemoryBackend.new
    Log.setup do |config|
      config.bind "sebas.tools.executor", :debug, backend
      config.bind "*", :error, Log::IOBackend.new
    end

    config = Sebas::Tools::Web::Config.from_yaml("fetch:\n  enabled: true\n")
    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Web.register_web_tools(registry, config)
    executor = Sebas::Tools::Executor.new(registry, Sebas::Channels::Registry.new)

    executor.run("web.fetch",
      JSON.parse(%({"url":"https://example.test/secret-path?token=abc123"})),
      observability_context)

    line = backend.entries.map(&.message.to_s).join("\n")
    line.should contain("tool web.fetch args=")
    line.should contain("[REDACTED]")
    line.should_not contain("secret-path")
    line.should_not contain("token=abc123")
  end
end
