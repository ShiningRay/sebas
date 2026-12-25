require "json"

# Provider 流式与 usage 值对象（M7.5-WP1 #451，契约 docs/design/proposals/tui-runtime-metrics.md §6.1/§6.2）：
# 这一层只做协议无关的归一化与事件定义，不读墙钟以外的状态、不推断 provider 语义。
# 所有 usage 字段可空——空表示 provider 未报告，绝不折叠成 0（§4.5 缺数据不渲染成 0）。
module Sebas
  module Providers
    # 非法 usage 读数（负数/非数值）：宁可报错也不落成 0。
    class UsageError < ::Exception
    end

    # 流式失败事件的重试语义（#451 §6.5/§6.6）：Provider 自己不知道 ResilientProvider
    # 的尝试归属，只能给出「可重试」与「服务端指示的等待」。是否真的重试仍由
    # ResilientProvider 依「是否已有非空文本」判定（§6.1：部分文本不可回放）。
    class StreamFailure < ::Exception
      getter? retryable : Bool
      getter retry_after : Time::Span?

      def initialize(message : String, @retryable : Bool = false, @retry_after : Time::Span? = nil)
        super(message)
      end
    end

    # JSON::Any#[]? 在显式 null 上会抛 "Expected Hash for #[]?(key : String), not Nil"
    # （不是返回 nil）。OpenAI-compatible 中转的每个流式分片可能带 `"usage": null`，
    # 因此解析层统一用这里的取字段语义：缺失、null、非对象都视为「未报告」。
    module JsonField
      def self.get(value : ::JSON::Any?, key : String) : ::JSON::Any?
        return unless hash = value.try(&.as_h?)
        child = hash[key]?
        return unless child
        child.raw.nil? ? nil : child
      end
    end

    # 归一化 usage（§6.1）。total_input_tokens 按 §4.4 的 provider 口径在解析时算好：
    # OpenAI-compatible 的 prompt_tokens 已含缓存；Anthropic 需自加 cache read/creation。
    record Usage,
      input_tokens : Int64? = nil,
      output_tokens : Int64? = nil,
      cached_input_tokens : Int64? = nil,
      cache_creation_input_tokens : Int64? = nil,
      thinking_tokens : Int64? = nil,
      total_input_tokens : Int64? = nil do
      # OpenAI-compatible：prompt_tokens / completion_tokens / prompt_tokens_details.cached_tokens
      def self.from_openai(payload : ::JSON::Any) : Usage
        details = JsonField.get(payload, "prompt_tokens_details")
        completion_details = JsonField.get(payload, "completion_tokens_details")
        input = int_field(payload, "prompt_tokens")
        new(
          input_tokens: input,
          output_tokens: int_field(payload, "completion_tokens"),
          cached_input_tokens: details ? int_field(details, "cached_tokens") : nil,
          cache_creation_input_tokens: nil,
          thinking_tokens: completion_details ? int_field(completion_details, "reasoning_tokens") : nil,
          total_input_tokens: input,
        )
      end

      # Anthropic：input / cache_read / cache_creation 三段相加才是全部输入（§4.4）。
      def self.from_anthropic(payload : ::JSON::Any) : Usage
        input = int_field(payload, "input_tokens")
        cache_read = int_field(payload, "cache_read_input_tokens")
        cache_creation = int_field(payload, "cache_creation_input_tokens")
        new(
          input_tokens: input,
          output_tokens: int_field(payload, "output_tokens"),
          cached_input_tokens: cache_read,
          cache_creation_input_tokens: cache_creation,
          thinking_tokens: nil,
          total_input_tokens: sum(input, cache_read, cache_creation),
        )
      end

      # 流式分片 usage 合并：message_start 给输入侧、message_delta 给输出侧。
      # 后到的非空值覆盖先到的，缺失字段沿用旧值（不把"未报告"降级成 nil）。
      def merge(other : Usage) : Usage
        Usage.new(
          input_tokens: other.input_tokens || input_tokens,
          output_tokens: other.output_tokens || output_tokens,
          cached_input_tokens: other.cached_input_tokens || cached_input_tokens,
          cache_creation_input_tokens: other.cache_creation_input_tokens || cache_creation_input_tokens,
          thinking_tokens: other.thinking_tokens || thinking_tokens,
          total_input_tokens: other.total_input_tokens || total_input_tokens,
        )
      end

      # §4.4 缓存命中率：cached / total；分母缺失/为 0/读数越界一律 nil（显示 n/a）。
      def cache_hit_rate : Float64?
        total = total_input_tokens
        cached = cached_input_tokens
        return unless total && cached
        return unless total.positive? && cached >= 0 && cached <= total
        cached.to_f / total.to_f
      end

      private def self.int_field(payload : ::JSON::Any, key : String) : Int64?
        hash = payload.as_h?
        return unless hash
        value = hash[key]?
        return unless value
        raw = value.raw
        number = case raw
                 when Int64   then raw
                 when Float64 then raw.to_i64
                 when Nil     then return
                 else              raise UsageError.new("#{key} must be a number, got #{raw.class}")
                 end
        raise UsageError.new("#{key} must not be negative (got #{number})") if number < 0
        number
      end

      private def self.sum(*values : Int64?) : Int64?
        present = values.to_a.compact
        return if present.empty?
        present.sum
      end
    end

    # 流式事件（§6.2）：事件自带时间点，避免消费方二次采样引入延迟。
    abstract class StreamEvent
      getter at : Time::Instant

      def initialize(@at : Time::Instant = Time.instant)
      end
    end

    class StreamStarted < StreamEvent
      def initialize(at : Time::Instant = Time.instant)
        super(at)
      end
    end

    class StreamTextDelta < StreamEvent
      getter text : String

      def initialize(@text : String, at : Time::Instant = Time.instant)
        super(at)
      end
    end

    class StreamCompleted < StreamEvent
      getter usage : Usage?
      # 首个非空文本 delta 的时间点：TTFT 的事实来源（§4.2）；无文本（纯工具/空回复）为 nil。
      getter first_text_at : Time::Instant?

      def initialize(@usage : Usage?, @first_text_at : Time::Instant?, at : Time::Instant = Time.instant)
        super(at)
      end
    end

    class StreamFailed < StreamEvent
      getter code : String
      getter message : String
      getter first_text_at : Time::Instant?
      getter? retryable : Bool
      getter retry_after : Time::Span?

      # §6.5：失败不携带 usage（部分文本不得伪装成成功完成），但保留已测得首文本时间。
      def initialize(@code : String, @message : String, @first_text_at : Time::Instant?,
                     @retryable : Bool = false, @retry_after : Time::Span? = nil,
                     at : Time::Instant = Time.instant)
        super(at)
      end
    end

    # 默认流式实现（§6.2 "默认实现可调用非流式 complete 并只产出 completed"）：
    # 非流式路径测不到首文本时间，first_text_at 一律 nil → 上游显示 n/a。
    module StreamDefaults
      def stream(messages : Array(Message), &block : StreamEvent -> Nil) : Nil
        started_at = Time.instant
        block.call(StreamStarted.new(started_at))
        completion = complete(messages)
        if completion.ok?
          first_text_at = completion.text.empty? ? nil : Time.instant
          block.call(StreamTextDelta.new(completion.text, first_text_at)) if first_text_at
          block.call(StreamCompleted.new(nil, first_text_at))
        else
          block.call(StreamFailed.new(
            code: "provider_error",
            message: completion.error || "provider request failed",
            first_text_at: nil,
            retryable: completion.retryable,
            retry_after: completion.retry_after,
          ))
        end
      end
    end
  end
end
