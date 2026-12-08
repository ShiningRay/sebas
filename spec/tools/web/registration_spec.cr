require "spec"
require "../../../src/tools/web/web_fetch_tool"
require "../../../src/platform/store/store"

# 工具面注册入口用例（M7.6-WP4 #484）。
#
# 三件事：能力开关决定「注册哪些」；注入的缓存真的被工具用上（不是「缓存对象
# 自己还在」）；白名单在注册**之后**裁剪（顺序反了会变成白名单没放行也能看见）。
def registration_config(yaml : String) : Sebas::Tools::Web::Config
  Sebas::Tools::Web::Config.from_yaml(yaml)
end

def registration_on_config : Sebas::Tools::Web::Config
  registration_config(<<-YAML)
    search:
      enabled: true
      searxng:
        base_url: http://127.0.0.1:8080
    fetch:
      enabled: true
    YAML
end

def registration_registry(config : Sebas::Tools::Web::Config) : Sebas::Tools::Registry
  registry = Sebas::Tools::Registry.new
  Sebas::Tools::Web.register_web_tools(registry, config)
  registry
end

def registration_context : Sebas::Tools::ToolContext
  store = Sebas::Platform::Store::Store.new(
    ::File.join(::Dir.tempdir, "web-registration-#{::Random::Secure.hex(6)}.db"))
  Sebas::Tools::ToolContext.new(
    session_key: "agent:main:local:tui:operator",
    account_id: "local",
    event_id: "evt-registration",
    store: store)
end

describe Sebas::Tools::Web do
  it "registers nothing while both capabilities stay disabled (default)" do
    registry = registration_registry(registration_config(""))
    registry.find("web.search").should be_nil
    registry.find("web.fetch").should be_nil
  end

  it "registers each capability independently" do
    search_only = registration_registry(registration_config(<<-YAML))
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      YAML
    search_only.find("web.search").should_not be_nil
    search_only.find("web.fetch").should be_nil

    fetch_only = registration_registry(registration_config(<<-YAML))
      fetch:
        enabled: true
      YAML
    fetch_only.find("web.fetch").should_not be_nil
    fetch_only.find("web.search").should be_nil

    both = registration_registry(registration_on_config)
    both.find("web.search").should_not be_nil
    both.find("web.fetch").should_not be_nil
  end

  # 行为证据：预置一条缓存命中项，注册出来的工具必须直接命中它。
  # 若工具自己新建了缓存（忽略注入），这次调用会真的去连 127.0.0.1:8080
  # ——连接被拒 → 返回错误而不是 cached:true，用例即红。
  it "makes the registered search tool use the injected cache" do
    config = registration_on_config
    cache = Sebas::Tools::Web::SearchCache.new(config.cache)
    provider = Sebas::Tools::Web::Search::Searxng.new(config)
    query = Sebas::Tools::Web::Search::SearchQuery.new("hit me", 1, nil, nil)
    cache.store(Sebas::Tools::Web::SearchCache.key_for(provider.fingerprint, query),
      Sebas::Tools::Web::SearchCache::Entry.new(
        [Sebas::Tools::Web::Search::SearchResult.new("cached", "https://example.com", "s", "e")],
        Time.instant))

    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Web.register_web_tools(registry, config, cache)
    tool = registry.find("web.search") || raise "web.search not registered"

    result = tool.run(JSON.parse(%({"query":"hit me","count":1})), registration_context)
    result.ok?.should be_true
    result.output.should contain(%("cached":true))
    result.output.should contain("cached")
  end

  it "makes the registered fetch tool use the injected fetch cache" do
    config = registration_on_config
    cache = Sebas::Tools::Web::FetchCache.new(config.cache)
    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Web.register_web_tools(registry, config, nil, cache)

    tool = registry.find("web.fetch") || raise "web.fetch not registered"
    tool.as(Sebas::Tools::Web::WebFetchTool).fetcher.cache.should be(cache)
  end

  # 顺序就是契约：apply_face 内部先注册再 restrict_to。把两步反过来
  # （先裁剪后注册）这个用例会变红——web 工具会留在白名单之外可见。
  it "registers before restricting so the whitelist can remove the web tools" do
    config = registration_on_config
    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Web.apply_face(registry, config,
      Sebas::Tools::Web::SearchCache.new(config.cache),
      Sebas::Tools::Web::FetchCache.new(config.cache),
      ["memory.*"])

    registry.find("web.search").should be_nil
    registry.find("web.fetch").should be_nil

    allowed = Sebas::Tools::Registry.new
    Sebas::Tools::Web.apply_face(allowed, config,
      Sebas::Tools::Web::SearchCache.new(config.cache),
      Sebas::Tools::Web::FetchCache.new(config.cache),
      ["web.search"])
    allowed.names.should eq(["web.search"])
  end
end
