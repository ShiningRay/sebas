require "json"

# 实时 LLM 指标（M7.5-WP4 #454）。
#
# 指标来自 gateway 的 `event.llm.request.*` 事件（#453 的 `llm.metrics`
# capability）与只读命令 `llm.metrics.snapshot`。这里只做**状态折叠**：
#
# - 按 `session_key` 隔离：一个会话的请求不会污染另一个会话的指标栏；
# - 新 `request_id` 覆盖旧请求，迟到的 `progress` / 终态事件按 `request_id`
#   丢弃（turn 内重试会换 request_id，旧事件不代表当前请求）；
# - 请求进行中**不估算上下文 tokens**：`ctx` 只在 completed 事件的 usage 里
#   取值，缺失就显示 `n/a`；
# - 事件断了超过 `STALE_AFTER` 没有新帧时标记 stale，让读者知道数字是旧的；
# - 快照对账按 `last_request_id` 去重：重连后重复应用同一请求没有意义。
module Sebas
  module Admin
    module TUI
      # 一次已完成请求的采样（最近 5 次均值只用它）
      record MetricSample, request_id : String, ttft_ms : Int64?,
        tokens_per_second : Float64?, cache_hit_rate : Float64?

      # 单个会话的实时指标状态
      class LlmMetrics
        # 超过这么久没有新事件就把数字标成 stale（与 30 秒轮询无关，这是事件流）
        STALE_AFTER = 5.seconds
        # 详情里展示的最近完成样本数（契约 §8.3：最近 5 次缓存均值）
        RECENT_LIMIT = 5

        getter last_request_id : String?
        getter request_id : String?
        getter? active : Bool
        getter? expanded : Bool
        getter model : String?
        getter provider : String?
        getter ttft_ms : Int64?
        getter tokens_per_second : Float64?
        getter cache_hit_rate : Float64?
        getter context_tokens : Int64?
        getter output_tokens : Int64?
        getter error_code : String?
        getter round : Int32
        getter updated_at : Time::Instant?
        getter recent_ttft_ms : Float64?
        getter recent_tokens_per_second : Float64?
        getter recent_cache_hit_rate : Float64?
        getter recent_samples : Int32
        # attempt 归属（§6.6）：重试与备用切换次数，独立展示便于解释性能变化
        getter retry_count : Int32
        getter fallback_count : Int32
        getter? reconciled : Bool

        def initialize
          @expanded = false
          @active = false
          @retry_count = 0
          @fallback_count = 0
          @reconciled = false
          @round = 0
          @recent_ttft_ms = nil
          @recent_tokens_per_second = nil
          @recent_cache_hit_rate = nil
          @recent_samples = 0
          @samples = [] of MetricSample
        end

        # 应用一条 `event.llm.request.*` 事件；返回是否真的改变了状态。
        #
        # `at` 只为测试注入时间，生产路径一律用当前单调时钟。
        def apply(type : String, payload : Hash(String, JSON::Any),
                  at : Time::Instant = Time.instant) : Symbol
          case type
          when "event.llm.request.started"   then start(payload, at)
          when "event.llm.request.progress"  then progress(payload, at)
          when "event.llm.request.completed" then finish(payload, at, failed: false)
          when "event.llm.request.failed"    then finish(payload, at, failed: true)
          else                                    :unknown
          end
        end

        # 应用 `llm.metrics.snapshot` 回执。
        #
        # 快照是**重连/切会话后的对账**：同一 `last_request_id` 已经应用过就不再
        # 覆盖（否则会把刚收到的更新更晚的事件回退成旧值）。
        def apply_snapshot(payload : Hash(String, JSON::Any),
                           at : Time::Instant = Time.instant) : Symbol
          last = payload["last_request_id"]?.try(&.as_s?)
          return :ignored if !last.nil? && last == @last_request_id && @last_request_id
          @reconciled = true
          @last_request_id = last if last
          @active = payload["active"]?.try(&.as_bool?) || false
          apply_snapshot_request(payload["request"]?.try(&.as_h?))
          apply_snapshot_recent(payload["recent_5"]?.try(&.as_h?))
          @updated_at = at
          :applied
        end

        private def apply_snapshot_request(request : Hash(String, JSON::Any)?) : Nil
          if request
            @request_id = request["request_id"]?.try(&.as_s?)
            @provider = request["provider"]?.try(&.as_s?)
            @model = request["model"]?.try(&.as_s?)
            @round = request["round"]?.try(&.as_i?) || 0
            @retry_count = request["retry_count"]?.try(&.as_i?) || 0
            @fallback_count = request["fallback_count"]?.try(&.as_i?) || 0
          elsif !@active
            @request_id = nil
          end
        end

        private def apply_snapshot_recent(recent : Hash(String, JSON::Any)?) : Nil
          return unless recent
          @recent_samples = recent["samples"]?.try(&.as_i?) || 0
          @recent_ttft_ms = number_of(recent["avg_ttft_ms"]?)
          @recent_tokens_per_second = recent["avg_tokens_per_second"]?.try(&.as_f?)
          @recent_cache_hit_rate = recent["avg_cache_hit_rate"]?.try(&.as_f?)
        end

        private def number_of(value : JSON::Any?) : Float64?
          value.try(&.as_f?) || value.try(&.as_i?.try(&.to_f64))
        end

        # 事件断流后的陈旧判定（不改变数据，只影响展示）
        def stale?(now : Time::Instant = Time.instant) : Bool
          stamp = @updated_at
          return false if stamp.nil?
          (now - stamp) > STALE_AFTER
        end

        # 有没有任何可展示的数字（决定是显示指标还是 `n/a`）
        def any_data? : Bool
          !@ttft_ms.nil? || !@tokens_per_second.nil? || !@cache_hit_rate.nil? ||
            !@context_tokens.nil?
        end

        def toggle_expanded : Bool
          @expanded = !@expanded
          @expanded
        end

        def toggle_expanded=(expanded : Bool)
          @expanded = expanded
        end

        # 切换会话或断开重连时清掉在途状态：旧请求的 progress 不该落进新会话
        def reset : Nil
          @request_id = nil
          @active = false
          @error_code = nil
        end

        private def start(payload : Hash(String, JSON::Any), at : Time::Instant) : Symbol
          id = payload["request_id"]?.try(&.as_s?)
          return :ignored if id.nil? || id.empty?
          @request_id = id
          @last_request_id = id
          @active = true
          @reconciled = false
          @error_code = nil
          @provider = payload["provider"]?.try(&.as_s?)
          @model = payload["model"]?.try(&.as_s?)
          @round = payload["round"]?.try(&.as_i?) || 0
          @updated_at = at
          :applied
        end

        private def progress(payload : Hash(String, JSON::Any), at : Time::Instant) : Symbol
          return :ignored unless current?(payload)
          @active = true
          @updated_at = at
          :applied
        end

        private def finish(payload : Hash(String, JSON::Any), at : Time::Instant,
                           failed : Bool) : Symbol
          return :ignored unless current?(payload)
          @active = false
          @updated_at = at
          @model = payload["model"]?.try(&.as_s?) || @model
          @retry_count = payload["retry_count"]?.try(&.as_i?) || 0
          @fallback_count = payload["fallback_count"]?.try(&.as_i?) || 0
          if failed
            @error_code = payload["error_code"]?.try(&.as_s?) || "unknown"
            @ttft_ms = nil
            @tokens_per_second = nil
            @cache_hit_rate = nil
            @output_tokens = nil
            return :applied
          end
          @error_code = nil
          @ttft_ms = integer_of(payload["ttft_ms"]?)
          @tokens_per_second = payload["tokens_per_second"]?.try(&.as_f?)
          @cache_hit_rate = payload["cache_hit_rate"]?.try(&.as_f?)
          if usage = payload["usage"]?.try(&.as_h?)
            @context_tokens = usage["total_input_tokens"]?.try(&.as_i64?) ||
                              usage["input_tokens"]?.try(&.as_i64?)
            @output_tokens = usage["output_tokens"]?.try(&.as_i64?)
          end
          record_sample(MetricSample.new(@request_id || "", @ttft_ms,
            @tokens_per_second, @cache_hit_rate))
          :applied
        end

        # 事件里的时长可能是整数或浮点（ttft 是 Float64），两种都要接住。
        private def integer_of(value : JSON::Any?) : Int64?
          value.try(&.as_i64?) || value.try(&.as_f?.try(&.to_i64))
        end

        # 迟到事件：`request_id` 与当前请求不一致就丢弃（含终态事件）
        private def current?(payload : Hash(String, JSON::Any)) : Bool
          id = payload["request_id"]?.try(&.as_s?)
          return false if id.nil?
          id == @request_id
        end

        # 采样入最近 5 次窗口；均值只对**有值**的字段求平均，缺样本就是 nil
        private def record_sample(sample : MetricSample) : Nil
          @samples << sample
          @samples.shift if @samples.size > RECENT_LIMIT
          @recent_samples = @samples.size
          @recent_ttft_ms = mean(@samples.compact_map(&.ttft_ms.try(&.to_f64)))
          @recent_tokens_per_second = mean(@samples.compact_map(&.tokens_per_second))
          @recent_cache_hit_rate = mean(@samples.compact_map(&.cache_hit_rate))
        end

        private def mean(values : Array(Float64)) : Float64?
          return if values.empty?
          values.sum / values.size
        end
      end

      # 按会话隔离的指标簿。事件与快照都经它落地，UI 只读当前选中会话。
      class MetricsBook
        # 会话数量上限：指标是旁路数据，不跟着左栏无限增长
        MAX_SESSIONS = 32

        def initialize
          @by_session = {} of String => LlmMetrics
          @order = [] of String
        end

        def size : Int32
          @by_session.size
        end

        # 取某会话的指标状态；未知会话返回空状态且**不登记**（只读路径不该改状态）
        def for(session_key : String) : LlmMetrics
          @by_session[session_key]? || LlmMetrics.new
        end

        # 应用事件；`session_key` 缺失或为空时不落账。
        def apply(type : String, payload : Hash(String, JSON::Any),
                  at : Time::Instant = Time.instant) : Symbol
          session_key = payload["session_key"]?.try(&.as_s?)
          return :ignored if session_key.nil? || session_key.empty?
          metrics = fetch(session_key)
          result = metrics.apply(type, payload, at)
          forget(session_key) if result == :ignored && metrics.updated_at.nil?
          result
        end

        # 应用快照回执：`llm.metrics.snapshot` 的 `session_key` 决定归属
        def apply_snapshot(payload : Hash(String, JSON::Any),
                           at : Time::Instant = Time.instant) : Symbol
          session_key = payload["session_key"]?.try(&.as_s?)
          return :ignored if session_key.nil? || session_key.empty?
          fetch(session_key).apply_snapshot(payload, at)
        end

        def clear : Nil
          @by_session.clear
          @order.clear
        end

        private def fetch(session_key : String) : LlmMetrics
          metrics = @by_session[session_key]? || LlmMetrics.new
          unless @by_session.has_key?(session_key)
            @by_session[session_key] = metrics
            @order << session_key
            evict
          end
          metrics
        end

        # 只读路径申请到的空实例不留在簿里
        private def forget(session_key : String) : Nil
          return unless @by_session[session_key]?.try(&.updated_at.nil?)
          @by_session.delete(session_key)
          @order.delete(session_key)
        end

        private def evict : Nil
          while @by_session.size > MAX_SESSIONS
            oldest = @order.shift?
            break if oldest.nil?
            @by_session.delete(oldest)
          end
        end
      end
    end
  end
end
