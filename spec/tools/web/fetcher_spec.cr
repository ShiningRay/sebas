require "spec"
require "../../../src/tools/web/fetcher"

# 抓取用例（M7.6-WP2 #482；契约 web-search-fetch.md §6.3、§9.2、§9.3、§12）。
#
# 桩服务是真 TCPServer + 手写响应：连接走注入的 opener，因此「目标判定为
# 公网 host」与「实际连到本机端口」可以同时成立，缓存与截断这两条路径不必
# 依赖真外网。
require "../../fixtures/web/loader"

# 一条预置响应：status / headers / body 都写死在桩里，服务收到任意请求都回同一份。
class StaticHttpStub
  @fiber : Fiber
  getter requests : Array(String)

  def initialize(@status : Int32, @content_type : String?, @body : String,
                 @headers : Hash(String, String) = {} of String => String)
    @requests = [] of String
    @server = HTTP::Server.new do |context|
      @requests << context.request.path
      context.response.status_code = @status
      @content_type.try { |declared| context.response.content_type = declared }
      @headers.each { |k, v| context.response.headers[k] = v }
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

# 按 URL 分派的桩：重定向用例需要「同一个 host 上不同 path 回不同状态」。
class RouteHttpStub
  @fiber : Fiber

  def initialize(routes : Hash(String, {Int32, String, String}),
                 headers : Hash(String, Hash(String, String)) = {} of String => Hash(String, String))
    @requests = [] of String
    @server = HTTP::Server.new do |context|
      @requests << context.request.path
      status, content_type, body = routes[context.request.path]? || {404, "text/plain", "not found"}
      context.response.status_code = status
      unless content_type.empty?
        context.response.content_type = content_type
      end
      headers[context.request.path]?.try(&.each { |name, value| context.response.headers[name] = value })
      context.response.print(body)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    @fiber = spawn { @server.listen }
    while !@server.listening?
      Fiber.yield
    end
  end

  getter requests : Array(String)

  def port : Int32
    @address.port
  end

  def stop : Nil
    @server.close
  end
end

def fetcher_config(yaml : String = "") : Sebas::Tools::Web::Config
  base = <<-YAML
    fetch:
      enabled: true
      timeout_ms: 5000
      allowed_hosts: [example.test]
    YAML
  Sebas::Tools::Web::Config.from_yaml(base + yaml)
end

# 注入 opener：目标 host 可以是公网名，连接落到本机桩端口。
def stub_fetcher(config : Sebas::Tools::Web::Config, port : Int32,
                 cache : Sebas::Tools::Web::FetchCache? = nil) : Sebas::Tools::Web::Fetcher
  # 解析结果用公网地址（缓存判定看的是解析结果，不是真实连接目标），
  # 连接仍落到本机桩端口——这样「公网 host + 本地桩」可以同时成立。
  guard = Sebas::Tools::Web::TransportGuard.new(config.fetch) do |_host, _port|
    [Socket::IPAddress.new("93.184.216.34", port)]
  end
  opener = Sebas::Tools::Web::Fetcher::Opener.new { |_target| TCPSocket.new("127.0.0.1", port) }
  Sebas::Tools::Web::Fetcher.new(config, guard: guard, cache: cache, opener: opener)
end

describe Sebas::Tools::Web::Fetcher do
  it "抓取 HTML 并提取正文与标题" do
    stub = StaticHttpStub.new(200, "text/html; charset=utf-8", web_fixture("article.html"))
    begin
      result = stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/article")
      result.status.should eq(200)
      result.content_type.should eq("text/html")
      result.title.should eq("文章标题示例")
      result.text.should contain("第一段正文")
      result.extractor.should eq(Sebas::Tools::Web::Extractor::VERSION)
      result.truncated.should be_false
      result.source_truncated.should be_false
      result.cached.should be_false
    ensure
      stub.stop
    end
  end

  it "text/plain 规范化换行与行尾空白" do
    stub = StaticHttpStub.new(200, "text/plain", web_fixture("plain.txt"))
    begin
      result = stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/plain.txt")
      result.content_type.should eq("text/plain")
      result.text.should eq("第一行纯文本\n第二行   有多余空白\n第三行")
      result.title.should be_nil
    ensure
      stub.stop
    end
  end

  it "application/json 美化输出" do
    stub = StaticHttpStub.new(200, "application/json", web_fixture("data.json"))
    begin
      result = stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/data.json")
      result.text.should contain("\"title\": \"示例\"")
      result.text.lines.size.should be > 3
    ensure
      stub.stop
    end
  end

  it "字符截断只切输出并置 truncated，缓存里保留全文" do
    body = "<html><body><article><p>" + ("字" * 400) + "</p></article></body></html>"
    stub = StaticHttpStub.new(200, "text/html", body)
    begin
      fetcher = stub_fetcher(fetcher_config, stub.port)
      first = fetcher.fetch("http://example.test/long", max_chars: 100)
      first.truncated.should be_true
      first.text.size.should eq(100)
      first.source_truncated.should be_false

      # 同一 URL 换更大的 max_chars：命中缓存但拿到更长的切片。
      second = fetcher.fetch("http://example.test/long", max_chars: 1000)
      second.cached.should be_true
      second.truncated.should be_false
      second.text.size.should eq(400)
      stub.requests.size.should eq(1)
    ensure
      stub.stop
    end
  end

  it "响应超过 max_response_bytes 时置 source_truncated" do
    body = "A" * 5_000
    stub = StaticHttpStub.new(200, "text/plain", body)
    begin
      result = stub_fetcher(fetcher_config("\n  max_response_bytes: 1024\n"), stub.port)
        .fetch("http://example.test/big")
      result.source_truncated.should be_true
      result.text.size.should eq(1024)
    ensure
      stub.stop
    end
  end

  it "不支持的 Content-Type 返回 unsupported_content_type" do
    stub = StaticHttpStub.new(200, "image/png", "PNGDATA")
    begin
      error = expect_fetch_error do
        stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/x.png")
      end
      error.code.should eq("unsupported_content_type")
    ensure
      stub.stop
    end
  end

  it "空正文返回 empty_extraction" do
    stub = StaticHttpStub.new(200, "text/html", "<html><body><script>x()</script></body></html>")
    begin
      error = expect_fetch_error do
        stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/empty")
      end
      error.code.should eq("empty_extraction")
    ensure
      stub.stop
    end
  end

  it "max_chars 越界或超配置上限返回 invalid_argument" do
    stub = StaticHttpStub.new(200, "text/plain", "x")
    begin
      fetcher = stub_fetcher(fetcher_config("\n  max_chars: 500\n"), stub.port)
      expect_fetch_error { fetcher.fetch("http://example.test/a", max_chars: 0) }
        .code.should eq("invalid_argument")
      expect_fetch_error { fetcher.fetch("http://example.test/a", max_chars: 60_000) }
        .code.should eq("invalid_argument")
      expect_fetch_error { fetcher.fetch("http://example.test/a", max_chars: 501) }
        .code.should eq("invalid_argument")
    ensure
      stub.stop
    end
  end

  it "非 http(s) 与 userinfo 归类为 invalid_url" do
    fetcher = stub_fetcher(fetcher_config, 1)
    expect_fetch_error { fetcher.fetch("ftp://example.test/x") }.code.should eq("invalid_url")
    expect_fetch_error { fetcher.fetch("http://u:p@example.test/x") }.code.should eq("invalid_url")
  end

  it "私网目标未在 allowlist 时返回 blocked_address" do
    config = fetcher_config
    guard = Sebas::Tools::Web::TransportGuard.new(config.fetch) do |_host, _port|
      [Socket::IPAddress.new("10.0.0.7", 80)]
    end
    fetcher = Sebas::Tools::Web::Fetcher.new(config, guard: guard)

    expect_fetch_error { fetcher.fetch("http://internal.test/x") }.code.should eq("blocked_address")
  end

  it "重定向逐跳跟随并返回 final_url" do
    stub = RouteHttpStub.new({
      "/start" => {302, "text/html", ""},
      "/hop"   => {302, "text/html", ""},
      "/final" => {200, "text/html", "<html><body><article><p>终点正文</p></article></body></html>"},
    }, headers: {
      "/start" => {"Location" => "/hop"},
      "/hop"   => {"Location" => "http://example.test/final"},
    })
    begin
      result = stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/start")
      result.status.should eq(200)
      result.final_url.should eq("http://example.test/final")
      result.text.should contain("终点正文")
      stub.requests.should eq(["/start", "/hop", "/final"])
    ensure
      stub.stop
    end
  end

  it "无 Location 的 3xx 按透明回传处理，不当成提取失败" do
    stub = RouteHttpStub.new({"/start" => {302, "text/html", ""}})
    begin
      result = stub_fetcher(fetcher_config, stub.port).fetch("http://example.test/start")
      result.status.should eq(302)
      result.final_url.should eq("http://example.test/start")
      result.text.should eq("")
    ensure
      stub.stop
    end
  end

  it "重定向超过 max_redirects 报 blocked_redirect" do
    stub = RouteHttpStub.new({
      "/a" => {302, "text/html", ""},
      "/b" => {302, "text/html", ""},
      "/c" => {302, "text/html", ""},
      "/d" => {302, "text/html", ""},
    }, headers: {
      "/a" => {"Location" => "/b"},
      "/b" => {"Location" => "/c"},
      "/c" => {"Location" => "/d"},
      "/d" => {"Location" => "/a"},
    })
    begin
      error = expect_fetch_error do
        stub_fetcher(fetcher_config("\n  max_redirects: 2\n"), stub.port).fetch("http://example.test/a")
      end
      error.code.should eq("blocked_redirect")
    ensure
      stub.stop
    end
  end

  it "缓存命中不打第二次远端，且本地目标不进缓存" do
    stub = StaticHttpStub.new(200, "text/plain", "cached-body")
    begin
      config = fetcher_config
      cache = Sebas::Tools::Web::FetchCache.new(config.cache)
      fetcher = stub_fetcher(config, stub.port, cache)

      first = fetcher.fetch("http://example.test/c")
      first.cached.should be_false
      second = fetcher.fetch("http://example.test/c")
      second.cached.should be_true
      stub.requests.size.should eq(1)

      # 切换成私网目标后同样的 URL 不缓存（私网目标绕过缓存写入）。
      # 这里的 guard 必须用 allowlisted 自己的 fetch 配置构造，否则
      # `allowed_hosts` 还是 example.test，localhost 会被判 blocked_address。
      allowlisted = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
        fetch:
          enabled: true
          allowed_hosts: [localhost]
        YAML
      private_guard = Sebas::Tools::Web::TransportGuard.new(allowlisted.fetch) do |_host, _port|
        [Socket::IPAddress.new("127.0.0.1", stub.port)]
      end
      private_opener = Sebas::Tools::Web::Fetcher::Opener.new { |_target| TCPSocket.new("127.0.0.1", stub.port) }
      private_fetcher = Sebas::Tools::Web::Fetcher.new(allowlisted, guard: private_guard,
        cache: Sebas::Tools::Web::FetchCache.new(allowlisted.cache), opener: private_opener)
      private_fetcher.fetch("http://localhost/p").cached.should be_false
      private_fetcher.fetch("http://localhost/p").cached.should be_false
    ensure
      stub.stop
    end
  end

  it "失败不写缓存" do
    stub = StaticHttpStub.new(200, "image/png", "PNG")
    begin
      config = fetcher_config
      cache = Sebas::Tools::Web::FetchCache.new(config.cache)
      fetcher = stub_fetcher(config, stub.port, cache)
      expect_fetch_error { fetcher.fetch("http://example.test/i.png") }
      cache.size.should eq(0)
    ensure
      stub.stop
    end
  end
end

# 抓取期望失败的收口：把异常变成值，避免每个用例写一遍 begin/rescue。
def expect_fetch_error(&) : Sebas::Tools::Web::FetchError
  yield
  raise "期望 FetchError，但抓取成功"
rescue ex : Sebas::Tools::Web::FetchError
  ex
end
