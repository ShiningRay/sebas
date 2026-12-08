require "./config"

module Sebas
  module Tools
    module Web
      # 进程内抓取缓存（M7.6-WP2 #482；契约 web-search-fetch.md §9.3）。
      #
      # 只缓存「已提取的完整文本」，不缓存原始响应字节：正文提取是确定性
      # 的，缓存文本等于缓存提取结果，省一次解析也省一份内存。键是规范化
      # URL + extractor 版本；`max_chars` 刻意不进键——命中后按本次值切片，
      # 于是「先要 2000 字、再要 20000 字」不会打两次远端。
      #
      # 生命周期：纯进程内，重启即空，正确性不依赖它。有界方式是双重上限
      # （条目数 + 总字节）加 TTL；淘汰按 LRU（命中即刷新位置），TTL 到期
      # 的条目在查找时直接判失效并顺手删除。
      class FetchCache
        record Entry, text : String, content_type : String, title : String?,
          extractor : String, source_truncated : Bool, stored_at : Time::Instant

        getter hits : Int64 = 0_i64
        getter misses : Int64 = 0_i64
        getter evictions : Int64 = 0_i64

        def initialize(@config : CacheConfig, @clock : Proc(Time::Instant) = -> { Time.instant })
          @entries = Hash(String, Entry).new
          @total_bytes = 0
        end

        def self.key_for(normalized_url : String, extractor : String) : String
          "#{extractor}\n#{normalized_url}"
        end

        # 命中返回条目并把该键挪到队尾（最近使用）；未启用缓存一律未命中，
        # 调用方不必先判断 `enabled?`。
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
            @total_bytes -= entry.text.bytesize
            @evictions += 1_i64
            @misses += 1_i64
            return
          end

          @entries[key] = entry
          @hits += 1_i64
          entry
        end

        # 写入并把总量压回上限。单条超过总字节上限时不写——否则一条大
        # 正文会把自己刚挤出去，白做一次淘汰。
        def store(key : String, entry : Entry) : Nil
          return unless @config.enabled?
          return if entry.text.bytesize > @config.max_total_bytes

          if previous = @entries.delete(key)
            @total_bytes -= previous.text.bytesize
          end
          @entries[key] = entry
          @total_bytes += entry.text.bytesize
          trim
        end

        def size : Int32
          @entries.size
        end

        def total_bytes : Int32
          @total_bytes
        end

        def clear : Nil
          @entries.clear
          @total_bytes = 0
        end

        private def trim : Nil
          while @entries.size > @config.max_entries || @total_bytes > @config.max_total_bytes
            oldest = @entries.keys.first?
            break if oldest.nil?

            removed = @entries.delete(oldest)
            @total_bytes -= removed.text.bytesize if removed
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
