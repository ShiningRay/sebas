require "./config"
require "./search/provider"

module Sebas
  module Tools
    module Web
      # 进程内搜索缓存（M7.6-WP3 #483；契约 web-search-fetch.md §9.3）。
      #
      # 与抓取缓存的区别只在键：搜索结果的键必须含 provider 与「有效配置
      # 指纹」（base_url / categories / language）以及规范化查询参数——配置一变
      # 键就变，旧条目在剩余 TTL 内自然过期、不会被新配置命中（§9.3）。
      #
      # 只缓存**成功且非空**的结果：契约 §6.2 明写「失败结果不缓存」，而空结果
      # 缓存与否只影响重复请求量；不缓存空结果可以让「实例刚恢复」时立刻拿到
      # 下一次真实结果，符合「空结果不是 provider 故障」的语义。
      class SearchCache
        record Entry, results : Array(Search::SearchResult), stored_at : Time::Instant

        getter hits : Int64 = 0_i64
        getter misses : Int64 = 0_i64
        getter evictions : Int64 = 0_i64

        def initialize(@config : CacheConfig, @clock : Proc(Time::Instant) = -> { Time.instant })
          @entries = Hash(String, Entry).new
        end

        # 键 = provider 指纹 + 规范化查询参数（§6.2 / §9.3）。
        # 参数顺序固定，避免「同样参数不同拼写」产生两条缓存。
        def self.key_for(fingerprint : String, query : Search::SearchQuery) : String
          String.build do |io|
            io << fingerprint
            io << "\nq=" << query.text
            io << "\ncount=" << query.count
            io << "\nlang=" << (query.language || "")
            io << "\ntime=" << (query.time_range || "")
          end
        end

        # 命中即刷新位置（LRU）；未启用缓存一律未命中，调用方不必先判 enabled?。
        def fetch(key : String) : Entry?
          unless @config.enabled?
            @misses += 1_i64
            return
          end

          entry = @entries.delete(key)
          if entry.nil?
            @misses += 1_i64
            return
          end
          if expired?(entry)
            @evictions += 1_i64
            @misses += 1_i64
            return
          end

          @entries[key] = entry
          @hits += 1_i64
          entry
        end

        # 写入并按条目数上限淘汰最久未用的。
        def store(key : String, entry : Entry) : Nil
          return unless @config.enabled?

          @entries.delete(key)
          @entries[key] = entry
          trim
        end

        def size : Int32
          @entries.size
        end

        def clear : Nil
          @entries.clear
        end

        private def trim : Nil
          while @entries.size > @config.max_entries
            oldest = @entries.keys.first?
            break if oldest.nil?

            @entries.delete(oldest)
            @evictions += 1_i64
          end
        end

        private def expired?(entry : Entry) : Bool
          @clock.call - entry.stored_at > @config.ttl_minutes.minutes
        end
      end
    end
  end
end
