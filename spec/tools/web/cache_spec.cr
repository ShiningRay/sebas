require "spec"
require "../../../src/tools/web/config"
require "../../../src/tools/web/cache"

# 抓取缓存用例（M7.6-WP2 #482；契约 web-search-fetch.md §9.3）。
#
# 时钟注入而非 sleep：TTL 用例若靠真实等待，整套 spec 会慢且抖动。
# helper 必须写在 describe 块外：Crystal 的 `def` 不能定义在块内。
def cache_entry(text : String, at : Time::Instant = Time.instant) : Sebas::Tools::Web::FetchCache::Entry
  Sebas::Tools::Web::FetchCache::Entry.new(text, "text/plain", nil, "v1", false, at)
end

def test_cache(enabled : Bool = true, ttl_minutes : Int32 = 15, max_entries : Int32 = 256,
               max_total_bytes : Int32 = 33_554_432,
               clock : Proc(Time::Instant) = -> { Time.instant }) : Sebas::Tools::Web::FetchCache
  yaml = <<-YAML
    enabled: #{enabled}
    ttl_minutes: #{ttl_minutes}
    max_entries: #{max_entries}
    max_total_bytes: #{max_total_bytes}
    YAML
  config = Sebas::Tools::Web::CacheConfig.from_yaml(yaml)
  Sebas::Tools::Web::FetchCache.new(config, clock)
end

describe Sebas::Tools::Web::FetchCache do
  it "命中返回条目并把计数分开记" do
    cache = test_cache
    entry = cache_entry("正文")
    cache.store("k", entry)

    hit = cache.fetch("k")
    hit.should_not be_nil
    (hit || raise "期望命中").text.should eq("正文")
    cache.hits.should eq(1)
    cache.misses.should eq(0)
  end

  it "未命中计入 misses 且返回 nil" do
    cache = test_cache
    cache.fetch("missing").should be_nil
    cache.misses.should eq(1)
  end

  it "TTL 到期后命中失效并顺手删除" do
    now = Time.instant
    cache = test_cache(ttl_minutes: 5, clock: -> { now })
    cache.store("k", cache_entry("正文", now))

    cache.fetch("k").should_not be_nil
    now = now + 6.minutes
    cache.fetch("k").should be_nil
    cache.size.should eq(0)
  end

  it "条目数超限按 LRU 淘汰最久未使用者" do
    cache = test_cache(max_entries: 2)
    cache.store("a", cache_entry("A"))
    cache.store("b", cache_entry("B"))
    cache.fetch("a")
    cache.store("c", cache_entry("C"))

    cache.fetch("b").should be_nil
    cache.fetch("a").should_not be_nil
    cache.fetch("c").should_not be_nil
  end

  it "总字节超限时继续淘汰直到低于上限" do
    cache = test_cache(max_entries: 10, max_total_bytes: 8)
    cache.store("a", cache_entry("AAAA"))
    cache.store("b", cache_entry("BBBB"))
    cache.total_bytes.should eq(8)
    cache.store("c", cache_entry("CCCC"))

    cache.total_bytes.should be <= 8
    cache.size.should eq(2)
  end

  it "单条超过总上限时不写入（否则刚写就被自己挤掉）" do
    cache = test_cache(max_total_bytes: 4)
    cache.store("big", cache_entry("0123456789"))

    cache.size.should eq(0)
    cache.fetch("big").should be_nil
  end

  it "缓存禁用时 store 与 fetch 都是空操作" do
    cache = test_cache(enabled: false)
    cache.store("k", cache_entry("正文"))

    cache.size.should eq(0)
    cache.fetch("k").should be_nil
    cache.misses.should eq(1)
  end

  it "键包含 extractor 版本，换提取器不会读到旧文本" do
    cache = test_cache
    cache.store(Sebas::Tools::Web::FetchCache.key_for("http://a.test/x", "v1"), cache_entry("旧"))

    cache.fetch(Sebas::Tools::Web::FetchCache.key_for("http://a.test/x", "v2")).should be_nil
    cache.fetch(Sebas::Tools::Web::FetchCache.key_for("http://a.test/x", "v1")).should_not be_nil
  end

  it "重复写同一键不重复计字节" do
    cache = test_cache
    cache.store("k", cache_entry("AAAA"))
    cache.store("k", cache_entry("BB"))

    cache.total_bytes.should eq(2)
    cache.size.should eq(1)
  end
end
