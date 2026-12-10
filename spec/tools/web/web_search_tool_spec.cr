# spec-external-ok: 同名指纹字符串用于区分工具实例，搜索走桩 provider
require "spec"
require "json"
require "../../../src/tools/web/web_search_tool"
require "../../../src/tools/web/search/searxng"
require "../../../src/platform/store/store"
require "../../fixtures/web/loader"

# `web.search` 工具面用例（M7.6-WP3 #483；契约 web-search-fetch.md §6.2、§11、§13）。
#
# 覆盖参数校验、输出外壳（不可信标记 + JSON）、count 切片与 truncated、
# 缓存命中与「失败不缓存」、配置指纹换键。HTTP 与落盘都不碰真网。

class SearchToolProvider < Sebas::Tools::Web::Search::Provider
  getter calls = 0

  def initialize(@results : Array(Sebas::Tools::Web::Search::SearchResult),
                 @error : Sebas::Tools::Web::Search::SearchError? = nil,
                 @fingerprint : String = "searxng|http://h|general|zh-CN")
  end

  def id : String
    "searxng"
  end

  def fingerprint : String
    @fingerprint
  end

  def search(query : Sebas::Tools::Web::Search::SearchQuery) : Sebas::Tools::Web::Search::NormalizedSearchResult
    @calls += 1
    error = @error
    raise error if error

    Sebas::Tools::Web::Search::NormalizedSearchResult.new(@results)
  end
end

# 固定响应的 transport：给「真实 provider + 真实工具」的组合探针用。
class SearchToolStaticTransport < Sebas::Tools::Web::Search::Transport
  def initialize(@status : Int32, @body : String)
  end

  def get(url : URI, timeout : Time::Span) : Sebas::Tools::Web::Search::TransportResponse
    Sebas::Tools::Web::Search::TransportResponse.new(@status, @body)
  end
end

def search_tool_config(enabled : Bool = true, cache_enabled : Bool = true) : Sebas::Tools::Web::Config
  Sebas::Tools::Web::Config.from_yaml(<<-YAML)
    search:
      enabled: #{enabled}
      searxng:
        base_url: http://127.0.0.1:8080
        timeout_ms: 8000
    cache:
      enabled: #{cache_enabled}
    YAML
end

def search_tool_results(count : Int32) : Array(Sebas::Tools::Web::Search::SearchResult)
  (1..count).map do |index|
    Sebas::Tools::Web::Search::SearchResult.new("title-#{index}", "https://example.com/#{index}",
      "snippet-#{index}", "engine-#{index}")
  end
end

def search_tool_context : Sebas::Tools::ToolContext
  dir = ::Dir.tempdir
  store = Sebas::Platform::Store::Store.new(::File.join(dir, "web-search-#{::Random::Secure.hex(6)}.db"))
  Sebas::Tools::ToolContext.new(
    session_key: "agent:main:local:tui:operator",
    account_id: "local",
    event_id: "evt-search",
    store: store)
end

def search_tool(config : Sebas::Tools::Web::Config,
                provider : Sebas::Tools::Web::Search::Provider,
                cache : Sebas::Tools::Web::SearchCache? = nil) : Sebas::Tools::Web::WebSearchTool
  Sebas::Tools::Web::WebSearchTool.new(provider, config,
    cache || Sebas::Tools::Web::SearchCache.new(config.cache))
end

describe Sebas::Tools::Web::WebSearchTool do
  it "declares itself as a read-only, safe, low-risk tool" do
    tool = search_tool(search_tool_config, SearchToolProvider.new(search_tool_results(1)))
    tool.name.should eq("web.search")
    tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    tool.replay.should eq(Sebas::Tools::ReplaySemantics::Safe)
    tool.risk.should eq(Sebas::Tools::Risk::Low)
    tool.description.should contain("untrusted")
  end

  it "wraps the JSON payload in the untrusted marker" do
    tool = search_tool(search_tool_config, SearchToolProvider.new(search_tool_results(3)))
    result = tool.run(JSON.parse(%({"query":"  searxng  "})), search_tool_context)

    result.ok?.should be_true
    output = result.output
    output.starts_with?("[UNTRUSTED_WEB_SEARCH provider=searxng]\n").should be_true
    output.ends_with?("[/UNTRUSTED_WEB_SEARCH]").should be_true

    payload = JSON.parse(output.lines[1..-2].join("\n"))
    payload["provider"].as_s.should eq("searxng")
    payload["query"].as_s.should eq("searxng") # 首尾空白已去掉
    payload["cached"].as_bool.should be_false
    payload["truncated"].as_bool.should be_false
    payload["results"].as_a.size.should eq(3)
    payload["results"][0]["title"].as_s.should eq("title-1")
    payload["results"][0]["url"].as_s.should eq("https://example.com/1")
    payload["results"][0]["snippet"].as_s.should eq("snippet-1")
    payload["results"][0]["engine"].as_s.should eq("engine-1")
  end

  it "honours count, defaults to 5 and flags truncation" do
    tool = search_tool(search_tool_config, SearchToolProvider.new(search_tool_results(8)))
    ctx = search_tool_context

    default = tool.run(JSON.parse(%({"query":"q"})), ctx)
    JSON.parse(default.output.lines[1..-2].join("\n"))["results"].as_a.size.should eq(5)

    sliced = tool.run(JSON.parse(%({"query":"q","count":2})), ctx)
    payload = JSON.parse(sliced.output.lines[1..-2].join("\n"))
    payload["results"].as_a.size.should eq(2)
    payload["truncated"].as_bool.should be_true
  end

  it "rejects malformed arguments with invalid_argument" do
    tool = search_tool(search_tool_config, SearchToolProvider.new(search_tool_results(1)))
    ctx = search_tool_context

    {
      %({}),
      %({"query":"   "}),
      %({"query":"#{"x" * 513}"}),
      %({"query":"q","count":0}),
      %({"query":"q","count":11}),
      %({"query":"q","count":1.5}),
      %({"query":"q","time_range":"decade"}),
      %({"query":"q","language":""}),
    }.each do |args|
      result = tool.run(JSON.parse(args), ctx)
      result.ok?.should be_false
      (result.error || "").should start_with("invalid_argument:")
    end
  end

  it "reuses the cache for identical queries and only calls the provider once" do
    provider = SearchToolProvider.new(search_tool_results(2))
    tool = search_tool(search_tool_config, provider)
    ctx = search_tool_context
    args = JSON.parse(%({"query":"cache me","count":2}))

    first = tool.run(args, ctx)
    second = tool.run(args, ctx)

    provider.calls.should eq(1)
    payload = JSON.parse(second.output.lines[1..-2].join("\n"))
    payload["cached"].as_bool.should be_true
    first.output.should_not eq(second.output)
  end

  it "does not cache failures" do
    error = Sebas::Tools::Web::Search::SearchError.new("rate_limited", "搜太勤了")
    broken = SearchToolProvider.new([] of Sebas::Tools::Web::Search::SearchResult, error)
    tool = search_tool(search_tool_config, broken)
    ctx = search_tool_context
    args = JSON.parse(%({"query":"fail"}))

    2.times { tool.run(args, ctx).ok?.should be_false }
    broken.calls.should eq(2)
  end

  it "shares the provider error code with the tool result" do
    error = Sebas::Tools::Web::Search::SearchError.new("provider_unavailable", "SearXNG 不可达")
    tool = search_tool(search_tool_config, SearchToolProvider.new([] of Sebas::Tools::Web::Search::SearchResult, error))
    result = tool.run(JSON.parse(%({"query":"q"})), search_tool_context)

    result.ok?.should be_false
    result.error.should eq("provider_unavailable: SearXNG 不可达")
  end

  it "misses the cache when the effective provider config fingerprint changes" do
    cache = Sebas::Tools::Web::SearchCache.new(search_tool_config.cache)
    first = SearchToolProvider.new(search_tool_results(1), nil, "searxng|http://a|general|zh-CN")
    second = SearchToolProvider.new(search_tool_results(1), nil, "searxng|http://b|general|zh-CN")
    ctx = search_tool_context
    args = JSON.parse(%({"query":"same"}))

    search_tool(search_tool_config, first, cache).run(args, ctx)
    search_tool(search_tool_config, second, cache).run(args, ctx)

    first.calls.should eq(1)
    second.calls.should eq(1) # 指纹变了 → 不能命中旧条目
  end

  # 组合探针（真实 provider + 真实工具 + fixture）：两侧各自用假对象测不出
  # 「provider 不切片、工具切片并把多余反映成 truncated」这条性质（§4.2.2 第 1 条）。
  it "slices the real provider page and flags truncation end to end" do
    config = search_tool_config
    provider = Sebas::Tools::Web::Search::Searxng.new(config,
      SearchToolStaticTransport.new(200, web_fixture("searxng_ok.json")))
    tool = search_tool(config, provider)
    ctx = search_tool_context

    sliced = tool.run(JSON.parse(%({"query":"组合","count":2})), ctx)
    payload = JSON.parse(sliced.output.lines[1..-2].join("\n"))
    payload["results"].as_a.size.should eq(2)
    payload["truncated"].as_bool.should be_true

    # 缓存命中路径也必须按本次 count 重新算 truncated
    cached = tool.run(JSON.parse(%({"query":"组合","count":2})), ctx)
    cached_payload = JSON.parse(cached.output.lines[1..-2].join("\n"))
    cached_payload["cached"].as_bool.should be_true
    cached_payload["truncated"].as_bool.should be_true

    # 要满整页时不再截断
    full = tool.run(JSON.parse(%({"query":"组合","count":3})), ctx)
    JSON.parse(full.output.lines[1..-2].join("\n"))["truncated"].as_bool.should be_false
  end

  it "reports an error when the capability is disabled" do
    tool = search_tool(search_tool_config(enabled: false), SearchToolProvider.new(search_tool_results(1)))
    result = tool.run(JSON.parse(%({"query":"q"})), search_tool_context)

    result.ok?.should be_false
    (result.error || "").should start_with("provider_configuration_error:")
  end
end
