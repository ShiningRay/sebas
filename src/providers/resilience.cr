require "./providers"

# Provider 可靠性外壳：单模型有界重试 + 显式备用模型链。
# 参考 OpenClaw/Hermes 的“先恢复当前模型，再推进备用候选”两阶段模型；
# 只重发单次补全，不重放工具循环，避免已完成副作用被再次执行。
module Sebas
  module Providers
    # max_attempts 含首次调用；0/负数在配置加载期拒绝，不在运行期静默修正。
    record RetryPolicy, max_attempts : Int32 = 3,
      initial_delay : Time::Span = 1.second,
      max_delay : Time::Span = 8.seconds

    alias Sleeper = Proc(Time::Span, Nil)

    # 单次 attempt 的原始指标（M7.5-WP1 #451，契约 tui-runtime-metrics.md §6.6）：
    # 只记时间点与 usage，不在这里换算 TTFT/tokens/s——派生值归 AttemptReport。
    record AttemptMetrics,
      index : Int32,
      model : String,
      started_at : Time::Instant,
      first_text_at : Time::Instant?,
      finished_at : Time::Instant?,
      usage : Usage?,
      error : String?,
      retryable : Bool = false,
      retry_after : Time::Span? = nil

    # attempt 汇总与派生指标。归属纪律（§6.6）：TTFT / tokens/s / 缓存命中率
    # 只取最终成功 attempt；失败 attempt 与退避等待不进入任何派生值。
    class AttemptReport
      getter attempts : Array(AttemptMetrics)
      # 同一候选内的额外尝试次数（不含首次），与备用切换分开计数。
      getter retry_count : Int32
      # 最终结果来自第几个候选（0 = 主模型，n = 第 n 个备用）。
      getter fallback_count : Int32

      def initialize(@attempts : Array(AttemptMetrics), @retry_count : Int32, @fallback_count : Int32)
      end

      def final : AttemptMetrics?
        @attempts.last?
      end

      def successful : AttemptMetrics?
        @attempts.reverse_each.find { |attempt| attempt.error.nil? }
      end

      def ttft_ms : Float64?
        attempt = successful || return
        first = attempt.first_text_at || return
        value = (first - attempt.started_at).total_milliseconds
        value >= 0 ? value : nil
      end

      def generation_ms : Float64?
        attempt = successful || return
        first = attempt.first_text_at || return
        finished = attempt.finished_at || return
        value = (finished - first).total_milliseconds
        value.positive? ? value : nil
      end

      def tokens_per_second : Float64?
        attempt = successful || return
        output = attempt.usage.try(&.output_tokens) || return
        return unless output.positive?
        generation = generation_ms || return
        output.to_f / (generation / 1000.0)
      end

      def cache_hit_rate : Float64?
        (successful || return).usage.try(&.cache_hit_rate)
      end
    end

    record AttemptResult, completion : Completion, report : AttemptReport

    class ResilientProvider < Provider
      getter model : String
      # 最近一次请求的 attempt 报告（complete 与 stream 共用），供运行期事件层读取。
      getter last_report : AttemptReport?

      def initialize(@candidates : Array(Provider), @policy : RetryPolicy = RetryPolicy.new,
                     @sleeper : Sleeper = ->(delay : Time::Span) { sleep delay },
                     @clock : Proc(Time::Instant) = -> { Time.instant })
        primary = @candidates.first? || raise ArgumentError.new("provider candidate chain must not be empty")
        @model = primary.model
      end

      def complete(messages : Array(Message)) : Completion
        complete_with_metrics(messages).completion
      end

      # 非流式补全 + attempt 归属（§6.6）。非流式路径测不到首文本时间，TTFT 保持 n/a。
      def complete_with_metrics(messages : Array(Message)) : AttemptResult
        attempts = [] of AttemptMetrics
        errors = [] of String
        fallback_count = 0
        @candidates.each_with_index do |candidate, index|
          fallback_count = index
          candidate_attempts = 0
          completion = complete_candidate(candidate, messages, attempts) do |per_candidate|
            candidate_attempts = per_candidate
          end
          if completion.ok? || !completion.retryable
            report = build_report(attempts, fallback_count)
            @last_report = report
            return AttemptResult.new(completion, report)
          end
          errors << "#{candidate.model}: #{completion.error}"
          if fallback = @candidates[index + 1]?
            Log.warn { "provider fallback: #{candidate.model} -> #{fallback.model}" }
          end
        end
        report = build_report(attempts, fallback_count)
        @last_report = report
        AttemptResult.new(Completion.error("all provider candidates failed: #{errors.join(" | ")}"), report)
      end

      # 流式补全 + attempt 归属（§6.6）。事件缓冲到有结论才下发：
      # 已产出非空文本后失败不再重试（部分文本不可撤回，§6.5），原样交付失败事件。
      def stream(messages : Array(Message), &block : StreamEvent -> Nil) : Nil
        attempts = [] of AttemptMetrics
        last_events = [] of StreamEvent
        errors = [] of String
        fallback_count = 0
        @candidates.each_with_index do |candidate, index|
          fallback_count = index
          candidate_attempts = 0
          loop do
            candidate_attempts += 1
            events, metrics = stream_attempt(candidate, messages, attempts.size + 1)
            attempts << metrics
            last_events = events
            # 成功，或已流出非空文本后失败：两者都以该 attempt 为最终结果。
            if metrics.error.nil? || metrics.first_text_at
              emit(events, attempts, fallback_count, block)
              return
            end
            errors << "#{candidate.model}: #{metrics.error}"
            break unless metrics.retryable
            break if candidate_attempts >= @policy.max_attempts
            delay = retry_delay_value(candidate_attempts, metrics.retry_after)
            if delay > @policy.max_delay
              Log.warn { "provider retry wait exceeds cap; advancing candidate (model=#{candidate.model})" }
              break
            end
            Log.warn { "provider retry scheduled (model=#{candidate.model}, attempt=#{candidate_attempts + 1}/#{@policy.max_attempts}, delay=#{delay})" }
            @sleeper.call(delay)
          end
          # 永久错误不推进备用链（与 complete 同口径）
          failed = last_events.last?
          break if failed.is_a?(StreamFailed) && !failed.retryable?
          if fallback = @candidates[index + 1]?
            Log.warn { "provider fallback: #{candidate.model} -> #{fallback.model}" }
          end
        end
        emit(last_events, attempts, fallback_count, block)
      end

      private def emit(events : Array(StreamEvent), attempts : Array(AttemptMetrics),
                       fallback_count : Int32, block : StreamEvent -> Nil) : Nil
        @last_report = build_report(attempts, fallback_count)
        events.each { |event| block.call(event) }
      end

      # retry_count 口径（§6.6）：总 attempt 数减去「每个候选的首次尝试」——
      # 备用切换不计入重试，二者独立暴露。
      private def build_report(attempts : Array(AttemptMetrics), fallback_count : Int32) : AttemptReport
        retries = attempts.size - (fallback_count + 1)
        AttemptReport.new(attempts, retries.positive? ? retries : 0, fallback_count)
      end

      # 单次 attempt：把 provider 事件流收齐，同时记录时间点与 usage。
      # 时间点全部来自事件本身，退避等待不会被算进任何一段时长。
      private def stream_attempt(candidate : Provider, messages : Array(Message),
                                 index : Int32) : Tuple(Array(StreamEvent), AttemptMetrics)
        events = [] of StreamEvent
        started_at = @clock.call
        first_text_at = nil
        finished_at = nil
        usage = nil
        failure = nil
        candidate.stream(messages) do |event|
          events << event
          case event
          when StreamTextDelta
            first_text_at ||= event.at
          when StreamCompleted
            first_text_at = event.first_text_at || first_text_at
            usage = event.usage
            finished_at = event.at
          when StreamFailed
            first_text_at = event.first_text_at || first_text_at
            finished_at = event.at
            failure = event
          end
        end
        metrics = AttemptMetrics.new(
          index: index, model: candidate.model, started_at: started_at,
          first_text_at: first_text_at, finished_at: finished_at || @clock.call,
          usage: failure ? nil : usage, error: failure.try(&.message),
          retryable: failure.try(&.retryable?) || false,
          retry_after: failure.try(&.retry_after),
        )
        {events, metrics}
      end

      # 返回补全结果；通过块回传本候选已用 attempt 次数（派生 retry_count）。
      private def complete_candidate(candidate : Provider, messages : Array(Message),
                                     attempts : Array(AttemptMetrics),
                                     &count : Int32 -> Nil) : Completion
        result = Completion.error("provider request failed")
        used = 0
        @policy.max_attempts.times do |attempt_index|
          used = attempt_index + 1
          started_at = @clock.call
          result = candidate.complete(messages)
          finished_at = @clock.call
          attempts << AttemptMetrics.new(
            index: attempts.size + 1, model: candidate.model, started_at: started_at,
            first_text_at: nil, finished_at: finished_at, usage: nil,
            error: result.error, retryable: result.retryable, retry_after: result.retry_after,
          )
          break if result.ok? || !result.retryable
          attempt = attempt_index + 1
          break if attempt >= @policy.max_attempts
          delay = retry_delay(result, attempt)
          if delay > @policy.max_delay
            Log.warn { "provider retry wait exceeds cap; advancing candidate (model=#{candidate.model})" }
            break
          end
          Log.warn { "provider retry scheduled (model=#{candidate.model}, attempt=#{attempt + 1}/#{@policy.max_attempts}, delay=#{delay})" }
          @sleeper.call(delay)
        end
        count.call(used)
        result
      end

      private def retry_delay(completion : Completion, attempt : Int32) : Time::Span
        retry_delay_value(attempt, completion.retry_after)
      end

      private def retry_delay_value(attempt : Int32, retry_after : Time::Span?) : Time::Span
        exponential = @policy.initial_delay * (1 << (attempt - 1))
        base = exponential < @policy.max_delay ? exponential : @policy.max_delay
        # 与 Hermes 同样用抖动避免多会话同步重试；总等待仍严格受 max_delay 约束。
        jitter = base * Random::Secure.rand * 0.25
        delay = base + jitter
        delay = @policy.max_delay if delay > @policy.max_delay
        if server_after = retry_after
          delay = server_after if server_after > delay
        end
        delay
      end
    end
  end
end
