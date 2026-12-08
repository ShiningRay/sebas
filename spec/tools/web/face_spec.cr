require "spec"
require "../../../src/tools/web/face"

# web 工具面持有者用例（M7.6-WP4 #484）。
#
# 只钉一件事：缓存实例跨 turn 复用、配置变化才重建。否则「同查询第二次命
# 缓存」在网关里永远不成立——每个 turn 都新建一个空缓存。
def face_config(ttl_minutes : Int32 = 15, max_entries : Int32 = 256) : Sebas::Tools::Web::Config
  Sebas::Tools::Web::Config.from_yaml(<<-YAML)
    cache:
      enabled: true
      ttl_minutes: #{ttl_minutes}
      max_entries: #{max_entries}
    YAML
end

def face_results : Array(Sebas::Tools::Web::Search::SearchResult)
  [Sebas::Tools::Web::Search::SearchResult.new("t", "https://example.com", "s", "e")]
end

describe Sebas::Tools::Web::Face do
  it "reuses the same cache instance while the cache config is unchanged" do
    config = face_config
    face = Sebas::Tools::Web::Face.new(config)
    first = face.cache

    face.cache.store("k", Sebas::Tools::Web::SearchCache::Entry.new(face_results, Time.instant))
    second = face.refresh(config)

    second.should be(first)             # 同一实例
    second.fetch("k").should_not be_nil # 条目活过了「下一 turn」
  end

  it "rebuilds the cache when the cache config changes" do
    face = Sebas::Tools::Web::Face.new(face_config)
    first = face.cache
    first.store("k", Sebas::Tools::Web::SearchCache::Entry.new(face_results, Time.instant))

    second = face.refresh(face_config(ttl_minutes: 1))
    second.should_not be(first)
    second.size.should eq(0) # 新上限生效，旧条目不带过去
  end
end
