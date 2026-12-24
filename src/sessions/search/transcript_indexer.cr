# frozen_string_literal: true

require "atomic"
require "../../log"
require "../../platform/store/transcript_search_store"

# 会话全文检索后台索引器（M11.5-WP2 #972，契约 transcript-full-text-search.md §4.3/§4.6）：
# 游标驱动的独立 supervisor 子树（同 IdleSealer，自带 start/stop，不挂 scheduler）。
# 每周期比较 MAX(transcripts.id) 与 memo transcript_search_cursor，大于游标即分批追平；
# 索引格式版本不等时清空 kind='session' 行、游标归零后重建。
# 单批至多 500 行、事务预算 50 ms（超时在当前行截断本批）；批间 Fiber.yield 并让出
# 至少 20 ms，批间不持数据库连接；单批失败整批回滚、游标不动、只 Log.warn；同一游标
# 连续失败 3 次后退避至最长 60 s，成功后恢复。
module Sebas
  module Sessions
    module Search
      class TranscriptIndexer
        Log = ::Sebas::Log.for("sessions.search.transcript_indexer")

        SCAN_INTERVAL             = 1.second
        BATCH_SIZE                = 500
        TRANSACTION_BUDGET        = 50.milliseconds
        INTER_BATCH_DELAY         = 20.milliseconds
        FAILURE_BACKOFF_THRESHOLD = 3
        INITIAL_BACKOFF           = 2.seconds
        MAX_BACKOFF               = 60.seconds

        getter scan_interval : ::Time::Span
        getter batch_size : Int32
        getter transaction_budget : ::Time::Span
        getter inter_batch_delay : ::Time::Span
        getter failure_threshold : Int32
        getter initial_backoff : ::Time::Span
        getter max_backoff : ::Time::Span
        getter consecutive_failures : Int32

        @running : Atomic(Bool)
        @generation : Atomic(Int32)
        @failed_cursor_id = -1_i64
        @backoff_until : ::Time::Instant? = nil

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @scan_interval : ::Time::Span = SCAN_INTERVAL,
                       @batch_size : Int32 = BATCH_SIZE,
                       @transaction_budget : ::Time::Span = TRANSACTION_BUDGET,
                       @inter_batch_delay : ::Time::Span = INTER_BATCH_DELAY,
                       @failure_threshold : Int32 = FAILURE_BACKOFF_THRESHOLD,
                       @initial_backoff : ::Time::Span = INITIAL_BACKOFF,
                       @max_backoff : ::Time::Span = MAX_BACKOFF,
                       @monotonic : Proc(::Time::Instant) = -> { ::Time.instant })
          @consecutive_failures = 0
          @running = Atomic(Bool).new(false)
          @generation = Atomic(Int32).new(0)
        end

        def running? : Bool
          @running.get
        end

        # 当前运行代号（每 start 一次 +1；E14 用于核对 reload 未重复 start）。
        def generation : Int32
          @generation.get
        end

        # 剩余退避时长（E5 失败退避可观察；未退避为 0）。
        def backoff_remaining : ::Time::Span
          until_at = @backoff_until
          return ::Time::Span.zero unless until_at
          remaining = until_at - @monotonic.call
          remaining > ::Time::Span.zero ? remaining : ::Time::Span.zero
        end

        def start : Nil
          return if @running.swap(true)
          generation = @generation.add(1) + 1
          Log.info { "transcript indexer started (interval=#{@scan_interval})" }
          spawn(name: "sebas-transcript-indexer") do
            while @running.get && @generation.get == generation
              begin
                catch_up_once
              rescue ex : ::Exception
                Log.warn(exception: ex) { "transcript indexer cycle failed; next tick retries" }
              end
              sleep @scan_interval
            end
          end
        end

        def stop : Nil
          @running.set(false)
        end

        # 同步追平入口（测试与验收用）：忽略退避立即尝试，失败仍按退避规则记录。
        # 返回本次实际写入的索引行数。
        def drain : Int32
          catch_up_once(ignore_backoff: true)
        end

        # 单轮追平（周期扫描调用；退避期内直接跳过、不查库）。
        # 返回本轮实际写入的索引行数。
        def catch_up_once(ignore_backoff : Bool = false) : Int32
          return 0 if !ignore_backoff && backing_off?
          cursor = @store.transcript_search_cursor
          if cursor.version != ::Sebas::Platform::Store::TRANSCRIPT_SEARCH_FORMAT_VERSION
            begin
              @store.reset_transcript_search_index
              on_success
              Log.info do
                "transcript search format changed (v#{cursor.version} -> " \
                "v#{::Sebas::Platform::Store::TRANSCRIPT_SEARCH_FORMAT_VERSION}); " \
                "index reset and rebuilding"
              end
            rescue ex : ::Exception
              Log.warn(exception: ex) { "transcript index format reset failed; next cycle retries" }
              return 0
            end
            cursor = ::Sebas::Platform::Store::TranscriptSearchCursor.new(
              ::Sebas::Platform::Store::TRANSCRIPT_SEARCH_FORMAT_VERSION, 0_i64)
          end
          max_id = @store.max_transcript_id
          return 0 unless max_id
          current = cursor.id
          total = 0
          while current < max_id
            batch = begin
              @store.index_transcripts_batch(current, @batch_size, @transaction_budget)
            rescue ex : ::Exception
              on_failure(current, ex)
              return total
            end
            total += batch.indexed
            on_success
            if batch.cursor <= current
              Log.warn { "transcript indexer made no progress (cursor=#{current})" }
              return total
            end
            current = batch.cursor
            if current < max_id
              # 批间让出：不持连接 + 至少 20 ms 间隔，避免饿死 turn 写入（连接池单连接）。
              Fiber.yield
              sleep @inter_batch_delay if @inter_batch_delay > ::Time::Span.zero
            end
          end
          total
        end

        private def backing_off? : Bool
          until_at = @backoff_until
          return false unless until_at
          if @monotonic.call < until_at
            true
          else
            @backoff_until = nil
            false
          end
        end

        private def on_success : Nil
          @consecutive_failures = 0
          @failed_cursor_id = -1_i64
          @backoff_until = nil
        end

        private def on_failure(cursor_id : Int64, ex : ::Exception) : Nil
          if @failed_cursor_id == cursor_id
            @consecutive_failures += 1
          else
            @failed_cursor_id = cursor_id
            @consecutive_failures = 1
          end
          if @consecutive_failures >= @failure_threshold
            exponent = Math.min(@consecutive_failures - @failure_threshold, 10)
            factor = (1_i64 << exponent).to_f64
            delay_ms = Math.min(@max_backoff.total_milliseconds,
              @initial_backoff.total_milliseconds * factor)
            @backoff_until = @monotonic.call + delay_ms.to_i64.milliseconds
          end
          Log.warn(exception: ex) do
            "transcript indexing batch failed (cursor=#{cursor_id} consecutive=#{@consecutive_failures}); " \
            "cursor unchanged, retried later"
          end
        end
      end
    end
  end
end
