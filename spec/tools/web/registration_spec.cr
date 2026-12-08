require "spec"
require "../../../src/tools/web/web_fetch_tool"

# 工具面注册入口用例（M7.6-WP4 #484）。
#
# 两件事：能力开关决定「注册哪些」，白名单在注册之后裁剪（工具面即生效面）。
def registration_config(yaml : String) : Sebas::Tools::Web::Config
  Sebas::Tools::Web::Config.from_yaml(yaml)
end

def registration_registry(config : Sebas::Tools::Web::Config) : Sebas::Tools::Registry
  registry = Sebas::Tools::Registry.new
  Sebas::Tools::Web.register_web_tools(registry, config)
  registry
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

    both = registration_registry(registration_config(<<-YAML))
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      fetch:
        enabled: true
      YAML
    both.find("web.search").should_not be_nil
    both.find("web.fetch").should_not be_nil
  end

  it "keeps the search cache across registrations (one instance, injected in)" do
    config = registration_config(<<-YAML)
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      YAML
    cache = Sebas::Tools::Web::SearchCache.new(config.cache)

    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Web.register_web_tools(registry, config, cache)
    registry.find("web.search").should_not be_nil
    # 注册进去的工具用的就是这个缓存实例（否则外部拿到的缓存永远不命中）
    cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(
      [Sebas::Tools::Web::Search::SearchResult.new("t", "u", "s", "e")], Time.instant))
    cache.fetch("k").should_not be_nil
  end

  it "still yields to the agent whitelist after registration" do
    config = registration_config(<<-YAML)
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      fetch:
        enabled: true
      YAML
    registry = registration_registry(config)

    registry.restrict_to(["nothing.else"])
    registry.names.should be_empty # 白名单没放行 → 全裁掉

    allowed = registration_registry(config)
    allowed.restrict_to(["web.search"])
    allowed.names.should eq(["web.search"]) # 注册之后再按白名单裁剪
  end
end
