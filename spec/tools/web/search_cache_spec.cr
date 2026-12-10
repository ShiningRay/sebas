# spec-external-ok: 管道分隔的缓存键指纹字符串，不是可解析的 URL，缓存层不建连接
require "spec"
require "json"
require "../../../src/tools/web/search_cache"

# 搜索缓存用例（M7.6-WP3 #483；契约 web-search-fetch.md §9.3）。
#
# 重点在键与失效：键必须含 provider 指纹与规范化查询参数；配置指纹变了不能
# 命中旧条目；TTL 到期即失效；条目数与总字节双重有界。
def search_cache_config(ttl_minutes : Int32 = 15, max_entries : Int32 = 256,
                        enabled : Bool = true,
                        max_total_bytes : Int32 = 33_554_432) : Sebas::Tools::Web::CacheConfig
  Sebas::Tools::Web::Config.from_yaml(<<-YAML).cache
    cache:
      enabled: #{enabled}
      ttl_minutes: #{ttl_minutes}
      max_entries: #{max_entries}
      max_total_bytes: #{max_total_bytes}
    YAML
end

def search_cache_query(text : String = "q", count : Int32 = 5,
                       language : String? = nil,
                       time_range : String? = nil) : Sebas::Tools::Web::Search::SearchQuery
  Sebas::Tools::Web::Search::SearchQuery.new(text, count, language, time_range)
end

def search_cache_results(titles : Array(String)) : Array(Sebas::Tools::Web::Search::SearchResult)
  titles.map { |title| Sebas::Tools::Web::Search::SearchResult.new(title, "https://example.com/x", "s", "e") }
end

describe Sebas::Tools::Web::SearchCache do
  it "keys on the provider fingerprint and every normalized query parameter" do
    base = Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query)
    base.should eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query))

    # 指纹（base_url / categories / language）变了 → 键必须变
    base.should_not eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://other|general|zh-CN", search_cache_query))
    # 查询文本、条数、语言、时间范围各自参与
    base.should_not eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query(text: "q2")))
    base.should_not eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query(count: 6)))
    base.should_not eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query(language: "en-US")))
    base.should_not eq(Sebas::Tools::Web::SearchCache.key_for("searxng|http://h|general|zh-CN", search_cache_query(time_range: "day")))
  end

  it "returns the stored results and refreshes recency on hit" do
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config)
    key = "k"
    cache.store(key, Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["a"]), Time.instant))

    entry = cache.fetch(key) || raise "expected a cache hit"
    entry.results.first.title.should eq("a")
    cache.hits.should eq(1_i64)
    cache.misses.should eq(0_i64)
  end

  it "expires entries after the configured TTL" do
    now = Time.instant
    clock = -> { now }
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config(ttl_minutes: 1), clock)
    cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["a"]), now))

    now = now + 61.seconds
    cache.fetch("k").should be_nil
    cache.evictions.should eq(1_i64)
    # 过期条目被删掉时字节记账必须同步扣减，否则总量只增不减
    cache.total_bytes.should eq(0)
  end

  it "evicts the least recently used entry beyond max_entries" do
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config(max_entries: 2))
    cache.store("a", Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["a"]), Time.instant))
    cache.store("b", Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["b"]), Time.instant))
    cache.fetch("a").should_not be_nil # a 变成最近使用
    cache.store("c", Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["c"]), Time.instant))

    cache.size.should eq(2)
    cache.fetch("b").should be_nil # 最久未用的 b 被淘汰
    cache.fetch("a").should_not be_nil
    cache.fetch("c").should_not be_nil
  end

  # 契约 §9.3 要求「条目数与总字节数双重有界」：只数条目不够。
  it "bounds the cache by total bytes as well as entry count" do
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config(max_total_bytes: 4_096))
    chunk = "x" * 5_000
    oversized = [Sebas::Tools::Web::Search::SearchResult.new(chunk, chunk, chunk, "e")]
    cache.store("oversized", Sebas::Tools::Web::SearchCache::Entry.new(oversized, Time.instant))
    cache.size.should eq(0) # 单条就超过总上限 → 不写

    # 条目数远未到上限，但字节超了：必须按字节淘汰（只数条目会全留）
    medium = [Sebas::Tools::Web::Search::SearchResult.new("m" * 300, "u" * 300, "s" * 300, "e")]
    20.times { |index| cache.store("m#{index}", Sebas::Tools::Web::SearchCache::Entry.new(medium, Time.instant)) }
    cache.size.should be < 20
    cache.total_bytes.should be <= 4_096
  end

  # 同一个键重复写入：字节记账必须替换而不是累加。
  it "replaces byte accounting when the same key is stored again" do
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config(max_total_bytes: 4_096))
    big = [Sebas::Tools::Web::Search::SearchResult.new("b" * 200, "u", "s", "e")]
    small = [Sebas::Tools::Web::Search::SearchResult.new("a", "b", "c", "d")]
    cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(big, Time.instant))
    before = cache.total_bytes

    cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(small, Time.instant))
    cache.size.should eq(1)
    cache.total_bytes.should be < before
    cache.total_bytes.should eq(Sebas::Tools::Web::SearchCache::Entry.new(small, Time.instant).bytesize)
  end

  it "does nothing when the cache is disabled" do
    cache = Sebas::Tools::Web::SearchCache.new(search_cache_config(enabled: false))
    cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(search_cache_results(["a"]), Time.instant))

    cache.size.should eq(0)
    cache.total_bytes.should eq(0)
    cache.fetch("k").should be_nil
  end
end
