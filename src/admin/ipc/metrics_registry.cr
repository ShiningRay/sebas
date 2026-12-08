require "json"
require "sync"

# LLM 指标注册表（M7.5-WP3 #453，契约 §8.3）：
# 进程内有界、按会话保留「当前活跃请求 + 最近一次终态 + 最近 5 次已完成」。
#
# 为什么由 IPC 层持这份状态：事件是低延迟提示（EventTap 满则丢弃），
# TUI 断线或丢事件后必须靠快照对账；而快照的数据源只能是进程内一份
# 有序副本。进程重启后允许为空——历史恢复不在首版范围内。
module Sebas
  module Admin
    module IPC
      # 当前活跃请求的可见字段（只含指标，绝不含正文/参数/凭据）。
      class ActiveRequest
        getter request_id : String
        getter turn_id : String
        getter round : Int32
        getter provider : String
        getter model : String
        getter started_at : String
        getter message_count : Int32
        getter elapsed_ms : Int64?
        getter estimated_output_tokens : Int64?
        getter estimated_tokens_per_second : Float64?

        def initialize(@request_id, @turn_id, @round, @provider, @model, @started_at, @message_count,
                       @elapsed_ms = nil, @estimated_output_tokens = nil, @estimated_tokens_per_second = nil)
        end

        def request_id=(value : String) : String
          @request_id = value
        end

        def elapsed_ms=(value : Int64?) : Int64?
          @elapsed_ms = value
        end

        def estimated_output_tokens=(value : Int64?) : Int64?
          @estimated_output_tokens = value
        end

        def estimated_tokens_per_second=(value : Float64?) : Float64?
          @estimated_tokens_per_second = value
        end

        def to_json_fragment : Hash(String, JSON::Any)
          {
            "request_id"                  => JSON::Any.new(@request_id),
            "state"                       => JSON::Any.new("active"),
            "turn_id"                     => JSON::Any.new(@turn_id),
            "round"                       => JSON::Any.new(@round.to_i64),
            "provider"                    => JSON::Any.new(@provider),
            "model"                       => JSON::Any.new(@model),
            "message_count"               => JSON::Any.new(@message_count.to_i64),
            "started_at"                  => JSON::Any.new(@started_at),
            "elapsed_ms"                  => JSON::Any.new(@elapsed_ms ? @elapsed_ms.as(Int64).to_i64 : nil),
            "estimated_output_tokens"     => JSON::Any.new(@estimated_output_tokens ? @estimated_output_tokens.as(Int64).to_i64 : nil),
            "estimated_tokens_per_second" => JSON::Any.new(@estimated_tokens_per_second),
          } of String => JSON::Any
        end
      end

      # 终态请求（completed/failed）：provider 权威值优先，缺值留 null。
      class TerminalRequest
        getter request_id : String
        getter state : String
        getter turn_id : String
        getter round : Int32
        getter model : String
        getter duration_ms : Int64?
        getter ttft_ms : Float64?
        getter generation_ms : Float64?
        getter input_tokens : Int64?
        getter output_tokens : Int64?
        getter cached_input_tokens : Int64?
        getter total_input_tokens : Int64?
        getter tokens_per_second : Float64?
        getter cache_hit_rate : Float64?
        getter error_code : String?
        getter finished_at : String
        # attempt 归属（§6.6）：重试与备用切换次数独立暴露，便于解释性能变化。
        getter retry_count : Int32
        getter fallback_count : Int32

        def initialize(@request_id, @state, @turn_id, @round, @model,
                       @duration_ms = nil, @ttft_ms = nil, @generation_ms = nil,
                       @input_tokens = nil, @output_tokens = nil, @cached_input_tokens = nil,
                       @total_input_tokens = nil, @tokens_per_second = nil, @cache_hit_rate = nil,
                       @error_code = nil, @finished_at = "",
                       @retry_count = 0, @fallback_count = 0)
        end

        def to_json_fragment : Hash(String, JSON::Any)
          {
            "request_id"          => JSON::Any.new(@request_id),
            "state"               => JSON::Any.new(@state),
            "turn_id"             => JSON::Any.new(@turn_id),
            "round"               => JSON::Any.new(@round.to_i64),
            "model"               => JSON::Any.new(@model),
            "duration_ms"         => JSON::Any.new(@duration_ms),
            "ttft_ms"             => JSON::Any.new(@ttft_ms),
            "generation_ms"       => JSON::Any.new(@generation_ms),
            "input_tokens"        => JSON::Any.new(@input_tokens),
            "output_tokens"       => JSON::Any.new(@output_tokens),
            "cached_input_tokens" => JSON::Any.new(@cached_input_tokens),
            "total_input_tokens"  => JSON::Any.new(@total_input_tokens),
            "tokens_per_second"   => JSON::Any.new(@tokens_per_second),
            "cache_hit_rate"      => JSON::Any.new(@cache_hit_rate),
            "retry_count"         => JSON::Any.new(@retry_count.to_i64),
            "fallback_count"      => JSON::Any.new(@fallback_count.to_i64),
            "error_code"          => JSON::Any.new(@error_code),
            "finished_at"         => JSON::Any.new(@finished_at),
          } of String => JSON::Any
        end
      end

      # 单个会话的状态桶。
      private class SessionMetrics
        property current : ActiveRequest?
        property last_terminal : TerminalRequest?
        property last_request_id : String?
        property touched_at : Time::Instant
        getter recent : Array(TerminalRequest)

        def initialize(@touched_at : Time::Instant = Time.instant)
          @current = nil
          @last_terminal = nil
          @last_request_id = nil
          @recent = [] of TerminalRequest
        end

        # 只保留最近 5 次已完成请求（失败的不进均值样本，契约 §8.3「最近 5 次已完成」）。
        def push_recent(terminal : TerminalRequest) : Nil
          @last_terminal = terminal
          @last_request_id = terminal.request_id
          return unless terminal.state == "completed"

          @recent << terminal
          while @recent.size > MetricsRegistry::RECENT_LIMIT
            @recent.shift
          end
        end
      end

      class MetricsRegistry
        RECENT_LIMIT =  5
        MAX_SESSIONS = 64

        @sessions = Hash(String, SessionMetrics).new
        @mutex = Mutex.new

        # 事件入口：四类 llm.request.* 的 payload 直接来自 Runtime（#452）。
        def apply(name : String, payload : JSON::Any) : Nil
          hash = payload.as_h?
          return if hash.nil?
          session_key = hash["session_key"]?.try(&.as_s?)
          return if session_key.nil? || session_key.empty?

          @mutex.synchronize do
            entry = @sessions[session_key] ||= begin
              evict_if_needed
              SessionMetrics.new
            end
            entry.touched_at = Time.instant
            case name
            when "llm.request.started"   then apply_started(entry, hash)
            when "llm.request.progress"  then apply_progress(entry, hash)
            when "llm.request.completed" then apply_terminal(entry, hash, "completed")
            when "llm.request.failed"    then apply_terminal(entry, hash, "failed")
            end
          end
        end

        # 快照（契约 §8.3）：活跃请求优先；否则返回该会话最近一次终态。
        def snapshot(session_key : String) : JSON::Any
          @mutex.synchronize do
            entry = @sessions[session_key]?
            request = if entry.nil?
                        nil
                      elsif current = entry.current
                        current.to_json_fragment
                      elsif terminal = entry.last_terminal
                        terminal.to_json_fragment
                      end
            recent = entry ? recent_summary(entry.recent) : recent_summary([] of TerminalRequest)
            JSON.parse(JSON.build do |json|
              json.object do
                json.field "session_key", session_key
                json.field "active", !entry.nil? && !entry.current.nil?
                json.field "last_request_id", (entry.try(&.last_request_id) || request.try(&.["request_id"]?))
                json.field "request", request.nil? ? nil : JSON::Any.new(request)
                json.field "recent_5", JSON::Any.new(recent)
                json.field "server_time", Time.utc.to_rfc3339
              end
            end)
          end
        end

        def sessions_count : Int32
          @mutex.synchronize { @sessions.size }
        end

        private def apply_started(entry : SessionMetrics, hash : Hash(String, JSON::Any)) : Nil
          request_id = hash["request_id"]?.try(&.as_s?) || return
          existing = entry.current
          if existing && existing.request_id == request_id
            return # 同一 request 的重复开始事件：幂等
          end
          entry.current = ActiveRequest.new(
            request_id: request_id,
            turn_id: hash["turn_id"]?.try(&.as_s?) || "",
            round: hash["round"]?.try(&.as_i?.try(&.to_i32)) || 0,
            provider: hash["provider"]?.try(&.as_s?) || "",
            model: hash["model"]?.try(&.as_s?) || "",
            started_at: hash["started_at"]?.try(&.as_s?) || Time.utc.to_rfc3339,
            message_count: hash["message_count"]?.try(&.as_i?.try(&.to_i32)) || 0,
          )
          entry.last_request_id = request_id
        end

        private def apply_progress(entry : SessionMetrics, hash : Hash(String, JSON::Any)) : Nil
          current = entry.current || return
          return unless current.request_id == (hash["request_id"]?.try(&.as_s?))

          current.elapsed_ms = hash["elapsed_ms"]?.try(&.as_i64?)
          current.estimated_output_tokens = hash["estimated_output_tokens"]?.try(&.as_i64?)
          current.estimated_tokens_per_second = hash["estimated_tokens_per_second"]?.try(&.as_f?)
        end

        private def apply_terminal(entry : SessionMetrics, hash : Hash(String, JSON::Any), state : String) : Nil
          request_id = hash["request_id"]?.try(&.as_s?) || return
          usage = hash["usage"]?.try(&.as_h?) || {} of String => JSON::Any
          terminal = TerminalRequest.new(
            request_id: request_id,
            state: state,
            turn_id: hash["turn_id"]?.try(&.as_s?) || "",
            round: hash["round"]?.try(&.as_i?.try(&.to_i32)) || 0,
            model: hash["model"]?.try(&.as_s?) || "",
            duration_ms: hash["duration_ms"]?.try(&.as_i64?),
            ttft_ms: hash["ttft_ms"]?.try(&.as_f?),
            generation_ms: hash["generation_ms"]?.try(&.as_f?),
            input_tokens: usage["input_tokens"]?.try(&.as_i64?),
            output_tokens: usage["output_tokens"]?.try(&.as_i64?),
            cached_input_tokens: usage["cached_input_tokens"]?.try(&.as_i64?),
            total_input_tokens: usage["total_input_tokens"]?.try(&.as_i64?),
            retry_count: hash["retry_count"]?.try(&.as_i?.try(&.to_i32)) || 0,
            fallback_count: hash["fallback_count"]?.try(&.as_i?.try(&.to_i32)) || 0,
            tokens_per_second: hash["tokens_per_second"]?.try(&.as_f?),
            cache_hit_rate: hash["cache_hit_rate"]?.try(&.as_f?),
            error_code: hash["error_code"]?.try(&.as_s?),
            finished_at: Time.utc.to_rfc3339,
          )
          entry.push_recent(terminal)
          current = entry.current
          entry.current = nil if current && current.request_id == request_id
        end

        # 均值只对「有值」的样本求平均，并回报有效数量（契约 §8.3 的「均值样本与有效数量」）。
        private def recent_summary(recent : Array(TerminalRequest)) : Hash(String, JSON::Any)
          {
            "samples"           => JSON::Any.new(recent.size.to_i64),
            "ttft_ms"           => mean(recent.map(&.ttft_ms)),
            "tokens_per_second" => mean(recent.map(&.tokens_per_second)),
            "cache_hit_rate"    => mean(recent.map(&.cache_hit_rate)),
            "input_tokens"      => mean(recent.compact_map(&.input_tokens).map(&.to_f64)),
            "effective"         => JSON::Any.new({
              "ttft_ms"           => JSON::Any.new(recent.count(&.ttft_ms)),
              "tokens_per_second" => JSON::Any.new(recent.count(&.tokens_per_second)),
              "cache_hit_rate"    => JSON::Any.new(recent.count(&.cache_hit_rate)),
              "input_tokens"      => JSON::Any.new(recent.count(&.input_tokens)),
            } of String => JSON::Any),
          } of String => JSON::Any
        end

        private def mean(values : Array(Float64?)) : JSON::Any
          present = values.compact
          return JSON::Any.new(nil) if present.empty?
          JSON::Any.new((present.sum / present.size).round(2))
        end

        private def evict_if_needed : Nil
          return if @sessions.size < MAX_SESSIONS
          oldest = @sessions.min_by? { |_key, value| value.touched_at }
          return unless oldest
          @sessions.delete(oldest[0])
        end
      end
    end
  end
end
