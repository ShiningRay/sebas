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

    class ResilientProvider < Provider
      getter model : String

      def initialize(@candidates : Array(Provider), @policy : RetryPolicy = RetryPolicy.new,
                     @sleeper : Sleeper = ->(delay : Time::Span) { sleep delay })
        primary = @candidates.first? || raise ArgumentError.new("provider candidate chain must not be empty")
        @model = primary.model
      end

      def complete(messages : Array(Message)) : Completion
        errors = [] of String
        @candidates.each_with_index do |candidate, index|
          completion = complete_candidate(candidate, messages)
          return completion if completion.ok?
          errors << "#{candidate.model}: #{completion.error}"
          # 永久错误直接终止：认证/参数/本地解析问题不因备用链而被盲目放大。
          return completion unless completion.retryable
          if fallback = @candidates[index + 1]?
            Log.warn { "provider fallback: #{candidate.model} -> #{fallback.model}" }
          end
        end
        Completion.error("all provider candidates failed: #{errors.join(" | ")}")
      end

      private def complete_candidate(candidate : Provider, messages : Array(Message)) : Completion
        result = Completion.error("provider request failed")
        @policy.max_attempts.times do |attempt_index|
          result = candidate.complete(messages)
          return result if result.ok? || !result.retryable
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
        result
      end

      private def retry_delay(completion : Completion, attempt : Int32) : Time::Span
        exponential = @policy.initial_delay * (1 << (attempt - 1))
        base = exponential < @policy.max_delay ? exponential : @policy.max_delay
        # 与 Hermes 同样用抖动避免多会话同步重试；总等待仍严格受 max_delay 约束。
        jitter = base * Random::Secure.rand * 0.25
        delay = base + jitter
        delay = @policy.max_delay if delay > @policy.max_delay
        if retry_after = completion.retry_after
          delay = retry_after if retry_after > delay
        end
        delay
      end
    end
  end
end
