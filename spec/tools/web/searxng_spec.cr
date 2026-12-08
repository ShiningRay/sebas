require "spec"
require "http/server"
require "../../../src/tools/web/search/searxng"
require "../../fixtures/web/loader"

# SearXNG provider 用例（M7.6-WP3 #483；契约 web-search-fetch.md §8、§12）。
#
# 覆盖：结果映射（含缺字段留空）、空结果、403（未开 JSON）、429、超时、连不上、
# 非法 JSON、请求参数拼装与配置指纹。HTTP 语义由 `SearchScriptedTransport`
# 注入，fixture 只提供响应正文。

class SearchScriptedTransport < Sebas::Tools::Web::Search::Transport
  getter urls = [] of URI

  def initialize(@respond : Proc(URI, Sebas::Tools::Web::Search::TransportResponse))
  end

  def get(url : URI, timeout : Time::Span) : Sebas::Tools::Web::Search::TransportResponse
    @urls << url
    @respond.call(url)
  end
end

class SearchRaisingTransport < Sebas::Tools::Web::Search::Transport
  def initialize(@error : Exception)
  end

  def get(url : URI, timeout : Time::Span) : Sebas::Tools::Web::Search::TransportResponse
    raise @error
  end
end

def search_provider_config(base_url : String = "http://127.0.0.1:8080",
                           language : String = "zh-CN",
                           categories : String = "general") : Sebas::Tools::Web::Config
  Sebas::Tools::Web::Config.from_yaml(<<-YAML)
    search:
      enabled: true
      provider: searxng
      searxng:
        base_url: #{base_url}
        categories: #{categories}
        language: #{language}
        timeout_ms: 8000
    YAML
end

def search_ok_query(count : Int32 = 5, language : String? = nil,
                    time_range : String? = nil) : Sebas::Tools::Web::Search::SearchQuery
  Sebas::Tools::Web::Search::SearchQuery.new("本地搜索", count, language, time_range)
end

describe Sebas::Tools::Web::Search::Searxng do
  it "maps fixture fields and leaves missing ones empty without inventing" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, web_fixture("searxng_partial.json"))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, transport)

    results = provider.search(search_ok_query).results
    results.size.should eq(2)
    results[0].url.should eq("https://example.com/only-url")
    results[0].title.should eq("")
    results[0].snippet.should eq("")
    results[0].engine.should eq("")
    results[1].title.should eq("Only a title")
    results[1].url.should eq("")
    results[1].snippet.should eq("Body without url or engine.")
  end

  it "returns an empty array for an empty result set instead of an error" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, web_fixture("searxng_empty.json"))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, transport)
    provider.search(search_ok_query).results.should be_empty
  end

  # provider 不按 count 切片：切片与 truncated 都由工具层决定（§4.2.2 第 1 条）。
  # 这里返回整页结果，工具层才可能知道「provider 给的比要的多」。
  it "returns the whole page regardless of count so the tool can slice" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, web_fixture("searxng_ok.json"))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, transport)
    provider.search(search_ok_query(count: 2)).results.size.should eq(3)
    provider.search(search_ok_query(count: 5)).results.size.should eq(3)
  end

  it "builds the documented query string" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, web_fixture("searxng_empty.json"))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(
      search_provider_config(base_url: "http://127.0.0.1:8080/searx"), transport)
    provider.search(search_ok_query(language: "en-US", time_range: "week"))

    url = transport.urls.first
    url.path.should eq("/searx/search")
    params = URI::Params.parse(url.query || raise "missing query string")
    params["q"].should eq("本地搜索")
    params["format"].should eq("json")
    params["categories"].should eq("general")
    params["language"].should eq("en-US")
    params["time_range"].should eq("week")
  end

  it "falls back to the configured language when the query omits it" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, web_fixture("searxng_empty.json"))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config(language: "ja-JP"), transport)
    provider.search(search_ok_query)

    params = URI::Params.parse(transport.urls.first.query || raise "missing query string")
    params["language"].should eq("ja-JP")
    params.has_key?("time_range").should be_false
  end

  it "maps 403 to provider_configuration_error with the search.formats hint" do
    transport = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(403, "Forbidden")
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, transport)

    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("provider_configuration_error")
    (error.message || "").should contain("search.formats")
  end

  it "maps 429 to rate_limited without retrying" do
    calls = 0
    transport = SearchScriptedTransport.new(->(_url : URI) {
      calls += 1
      Sebas::Tools::Web::Search::TransportResponse.new(429, "slow down")
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, transport)

    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("rate_limited")
    calls.should eq(1) # 不自动重试
  end

  it "maps timeouts, refused connections and 5xx to the documented codes" do
    timeout_provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config,
      SearchRaisingTransport.new(IO::TimeoutError.new("timeout")))
    timeout_error = expect_raises(Sebas::Tools::Web::Search::SearchError) do
      timeout_provider.search(search_ok_query)
    end
    timeout_error.code.should eq("timeout")

    refused = Sebas::Tools::Web::Search::Searxng.new(search_provider_config,
      SearchRaisingTransport.new(Socket::Error.new("connection refused")))
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { refused.search(search_ok_query) }
    error.code.should eq("provider_unavailable")

    server_error = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(502, "bad gateway")
    })
    backend = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, server_error)
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { backend.search(search_ok_query) }
    error.code.should eq("provider_unavailable")
  end

  it "rejects non-object payloads, non-JSON bodies and payloads without a results array" do
    invalid = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, "<html>not json</html>")
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, invalid)
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("provider_configuration_error")

    shaped = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, %({"unexpected": true}))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, shaped)
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("provider_configuration_error")

    # 顶层不是对象（数组 / null / 标量）同样是「实例没开 JSON」，不能抛裸异常
    ["[]", "null", %("oops"), "42"].each do |body|
      bad_top = SearchScriptedTransport.new(->(_url : URI) {
        Sebas::Tools::Web::Search::TransportResponse.new(200, body)
      })
      provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, bad_top)
      error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
      error.code.should eq("provider_configuration_error")
    end

    # results 里元素不是对象：不要返回四字段全空的「像真结果」的占位
    bad_item = SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, %({"results":[{"title":"ok"}, 7]}))
    })
    provider = Sebas::Tools::Web::Search::Searxng.new(search_provider_config, bad_item)
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("provider_configuration_error")
  end

  it "fails closed when the provider has no base_url" do
    config = Sebas::Tools::Web::Config.from_yaml("search:\n  enabled: false\n")
    provider = Sebas::Tools::Web::Search::Searxng.new(config,
      SearchScriptedTransport.new(->(_url : URI) {
        Sebas::Tools::Web::Search::TransportResponse.new(200, "{}")
      }))
    error = expect_raises(Sebas::Tools::Web::Search::SearchError) { provider.search(search_ok_query) }
    error.code.should eq("provider_configuration_error")
  end

  # 真 HTTP 走一遍：证明 `HttpTransport`（URI 拼装、request_target、状态码读取）
  # 本身可用，而不是只证明了一个被注入的假实现。搜索 provider 的地址是运维配置，
  # 指到本机桩不违反私网禁令（契约 §9.1 第 7 条）。
  it "works against a real HTTP server through the default transport" do
    server = HTTP::Server.new do |context|
      context.response.content_type = "application/json"
      context.response.print(web_fixture("searxng_ok.json"))
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn do
      server.listen
    rescue
      # 收尾 close 之后 listen 会抛，这里只是本机桩，忽略即可
    end
    begin
      config = search_provider_config("http://127.0.0.1:#{address.port}")
      provider = Sebas::Tools::Web::Search::Searxng.new(config)
      results = provider.search(search_ok_query(count: 2)).results
      results.size.should eq(3) # provider 不按 count 切片，切片在工具层
      results.first.title.should eq("Alpha deployment notes")
    ensure
      server.close
    end
  end

  it "changes the cache fingerprint when the effective provider config changes" do
    base = Sebas::Tools::Web::Search::Searxng.new(search_provider_config("http://127.0.0.1:8080"), SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, "{}")
    }))
    other_port = Sebas::Tools::Web::Search::Searxng.new(search_provider_config("http://127.0.0.1:9090"), SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, "{}")
    }))
    other_language = Sebas::Tools::Web::Search::Searxng.new(search_provider_config("http://127.0.0.1:8080", language: "en-US"), SearchScriptedTransport.new(->(_url : URI) {
      Sebas::Tools::Web::Search::TransportResponse.new(200, "{}")
    }))

    base.fingerprint.should_not eq(other_port.fingerprint)
    base.fingerprint.should_not eq(other_language.fingerprint)
    base.fingerprint.should contain("searxng")
    base.fingerprint.should contain("8080")
  end
end
