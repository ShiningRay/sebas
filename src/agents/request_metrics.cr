require "json"
require "../log"
require "../providers/providers"

# LLM 请求指标（M7.5-WP2 #452，契约 docs/design/proposals/tui-runtime-metrics.md §7）。
#
# 这一层只做三件事：给每次 provider 调用一个稳定 `request_id`、把流式事件折成指标、
# 按 200ms 节流发出四类事件。载荷只含指标——正文、工具参数、凭据一律不进（§3 非目标）；
# 缺数据留空（nil），不折叠成 0（§4.5）。
module Sebas
  module Agents
    module RequestMetrics
      # §7.2：进度建议 200–250ms 节流；首个非空文本立即发一次。
      PROGRESS_INTERVAL = 200.milliseconds

      # 估算口径与 IdleSealer/LLMCompactor 同源：CJK 每字 1 token，其余 4 字符 1 token。
      # 仅用于「流式中的粗估」，绝不用它冒充 provider 的权威 usage。
      CJK_START = 0x2E80

      def self.estimate_tokens(text : String) : Int64
        cjk = 0
        other = 0
        text.each_char do |char|
          if char.ord >= CJK_START
            cjk += 1
          else
            other += 1
          end
        end
        (cjk + (other + 3) // 4).to_i64
      end

      # 事件发射器：(事件名, 载荷)。nil 表示未装配，调用方退回非流式 `complete`。
      alias Sink = Proc(String, ::JSON::Any, Nil)

      # 单次请求的跟踪器。时间点全部取自流式事件自带的 `at`，消费方不二次采样。
      class Tracker
        getter request_id : String
        getter text : String = ""
        getter usage : ::Sebas::Providers::Usage?
        getter error_code : String?
        getter error_message : String?
        getter finished_at : Time::Instant?
        # attempt 归属（§6.6）：同一候选内的额外尝试与备用模型切换分开计数，
        # 由调用方在 provider 返回后从 AttemptReport 回填。
        getter retry_count : Int32 = 0
        getter fallback_count : Int32 = 0

        def initialize(@request_id : String, @session_key : String, @turn_id : String, @round : Int32,
                       @provider : String, @model : String, @sink : Sink,
                       @started_at : Time::Instant = Time.instant)
          @first_text_at = nil.as(Time::Instant?)
          @last_text_at = nil.as(Time::Instant?)
          @last_progress_at = nil.as(Time::Instant?)
          @retryable = false
          @retry_after = nil.as(Time::Span?)
          @finished = false
        end

        # attempt 归属（§6.6）：失败 attempt 与退避等待不进派生值，只把次数透出。
        def attach_report(report : ::Sebas::Providers::AttemptReport) : Nil
          @retry_count = report.retry_count
          @fallback_count = report.fallback_count
          # 最终 model 归成功 attempt（§6.6）：备用接棒后不能继续报主模型名。
          if model = report.successful.try(&.model)
            @model = model
          end
        end

        # §7.1 开始事件：身份 + provider/model + 消息条数。
        def start(message_count : Int32) : Nil
          emit("llm.request.started", JSON.parse(JSON.build do |json|
            json.object do
              json.field "request_id", @request_id
              json.field "session_key", @session_key
              json.field "turn_id", @turn_id
              json.field "round", @round
              json.field "provider", @provider
              json.field "model", @model
              json.field "message_count", message_count
              # 墙上时钟只做「何时开始」的展示；所有时长一律用单调钟的 @started_at。
              json.field "started_at", Time.utc.to_rfc3339
            end
          end))
        end

        # 把 provider 事件折成指标；首个非空 delta 记 TTFT 事实，其余按节流发进度。
        def observe(event : ::Sebas::Providers::StreamEvent) : Nil
          case event
          when ::Sebas::Providers::StreamTextDelta
            return if event.text.empty?

            @text += event.text
            first = @first_text_at.nil?
            @first_text_at ||= event.at
            @last_text_at = event.at
            progress(event.at, force: first)
          when ::Sebas::Providers::StreamCompleted
            @usage = event.usage
            @first_text_at ||= event.first_text_at
          when ::Sebas::Providers::StreamFailed
            @error_code = event.code
            @error_message = event.message
            @retryable = event.retryable?
            @retry_after = event.retry_after
            @first_text_at ||= event.first_text_at
          end
        end

        # provider 直接抛异常（没走事件通道）：记为失败且不携带 usage。
        def fail_with(code : String, message : String?) : Nil
          @error_code = code
          @error_message = message
        end

        def finish : Nil
          return if @finished

          @finished = true
          @finished_at = Time.instant
          if code = @error_code
            emit("llm.request.failed", failed_payload(code))
          else
            emit("llm.request.completed", completed_payload)
          end
        end

        # 折成 runtime 原有的 Completion，工具循环与 hook 语义保持不变。
        def completion : ::Sebas::Providers::Completion
          if message = @error_message
            ::Sebas::Providers::Completion.error(message, retryable: @retryable, retry_after: @retry_after)
          else
            ::Sebas::Providers::Completion.new(@text, nil)
          end
        end

        # 真实归一化 usage 的 JSON 形态；没拿到就返回空对象（与 #452 之前一致）。
        def usage_json : ::JSON::Any
          usage = @usage || return ::JSON.parse("{}")
          # Usage 是纯 record（没有 JSON::Serializable），逐字段写，缺值留 null。
          ::JSON.parse(JSON.build do |json|
            json.object do
              json.field "input_tokens", usage.input_tokens
              json.field "output_tokens", usage.output_tokens
              json.field "cached_input_tokens", usage.cached_input_tokens
              json.field "cache_creation_input_tokens", usage.cache_creation_input_tokens
              json.field "thinking_tokens", usage.thinking_tokens
              json.field "total_input_tokens", usage.total_input_tokens
            end
          end)
        end

        private def progress(at : Time::Instant, force : Bool) : Nil
          last = @last_progress_at
          return if !force && last && (at - last) < PROGRESS_INTERVAL

          @last_progress_at = at
          elapsed_ms = (at - @started_at).total_milliseconds.to_i64
          estimated = RequestMetrics.estimate_tokens(@text)
          rate = elapsed_ms.positive? ? estimated * 1000.0 / elapsed_ms : nil
          emit("llm.request.progress", JSON.parse(JSON.build do |json|
            json.object do
              json.field "request_id", @request_id
              json.field "session_key", @session_key
              json.field "elapsed_ms", elapsed_ms
              json.field "estimated_output_tokens", estimated
              rate ? json.field("estimated_tokens_per_second", rate.round(1)) : json.field("estimated_tokens_per_second", nil)
            end
          end))
        end

        private def completed_payload : ::JSON::Any
          now = @finished_at || Time.instant
          generation_ms = generation_ms(now)
          output = @usage.try(&.output_tokens) || RequestMetrics.estimate_tokens(@text)
          rate = tokens_per_second(output, generation_ms)
          JSON.parse(JSON.build do |json|
            json.object do
              json.field "request_id", @request_id
              json.field "session_key", @session_key
              json.field "turn_id", @turn_id
              json.field "round", @round
              json.field "duration_ms", (now - @started_at).total_milliseconds.to_i64
              json.field "ttft_ms", ttft_ms
              json.field "generation_ms", generation_ms
              json.field "usage", usage_json
              json.field "tokens_per_second", rate
              json.field "cache_hit_rate", @usage.try(&.cache_hit_rate)
              json.field "retry_count", @retry_count
              json.field "fallback_count", @fallback_count
              json.field "model", @model
            end
          end)
        end

        private def failed_payload(code : String) : ::JSON::Any
          now = @finished_at || Time.instant
          JSON.parse(JSON.build do |json|
            json.object do
              json.field "request_id", @request_id
              json.field "session_key", @session_key
              json.field "turn_id", @turn_id
              json.field "round", @round
              json.field "duration_ms", (now - @started_at).total_milliseconds.to_i64
              json.field "ttft_ms", ttft_ms
              json.field "error_code", code
              json.field "retry_count", @retry_count
              json.field "fallback_count", @fallback_count
              json.field "model", @model
            end
          end)
        end

        # TTFT 只认「首个非空文本 delta 的时间」这个事实来源；没有就留 nil（不合成）。
        private def ttft_ms : Float64?
          first = @first_text_at || return
          value = (first - @started_at).total_milliseconds
          value >= 0 ? value : nil
        end

        private def generation_ms(now : Time::Instant) : Float64?
          first = @first_text_at || return
          last = @last_text_at || now
          value = (last - first).total_milliseconds
          value >= 0 ? value : nil
        end

        private def tokens_per_second(tokens : Int64, generation_ms : Float64?) : Float64?
          ms = generation_ms || return
          return if ms <= 0

          (tokens * 1000.0 / ms).round(1)
        end

        private def emit(name : String, payload : ::JSON::Any) : Nil
          @sink.call(name, payload)
        rescue ex : ::Exception
          # 指标是旁路：发射失败不能影响 turn。
          ::Sebas::Log.for("agents.runtime").debug(exception: ex) { "llm metrics emit failed (event=#{name})" }
        end
      end
    end
  end
end
