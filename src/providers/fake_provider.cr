require "./providers"

# FakeProvider：确定性测试/端到端演练用 Provider（M0-WP5/WP8；不触网）
module Sebas
  module Providers
    class FakeProvider < Provider
      property delay : Time::Span = Time::Span.zero

      # 受控失败（M6.6-WP4 #354）：每 N 次调用返回一次 Completion.error，
      # nil = 永不失败。仅影响本 provider 的 complete 返回值，供基准 harness
      # 验证失败终态对账（batch → failed）；绝不改变其他 provider 行为。
      property failure_every : Int32? = nil

      # 回复脚本：按调用次序返回；耗尽后回声最后一轮用户消息
      def initialize(@model : String = "fake/chat", @script : Array(String) = [] of String)
        super(@model)
        @cursor = 0
        @calls = 0
        @mutex = Mutex.new
      end

      def complete(messages : Array(Message)) : Completion
        sleep @delay unless @delay.total_nanoseconds.zero?
        @mutex.synchronize do
          @calls += 1
          if (every = @failure_every) && every.positive? && (@calls % every).zero?
            return Completion.error("fake controlled failure (call ##{@calls})")
          end
          if @cursor < @script.size
            text = @script[@cursor]
            @cursor += 1
            Completion.new(text, nil)
          else
            last_user = messages.reverse_each.find(&.role.==("user"))
            Completion.new("echo: #{last_user.try(&.content) || ""}", nil)
          end
        end
      end

      # 确定性流式脚本（#451，契约 tui-runtime-metrics.md §6.2）：
      # stream_script 每元素 = 一次 stream 调用的非空增量序列；
      # stream_failures 按调用次序在首文本前注入失败（可重试路径）；
      # stream_failures_after_text 先放出脚本增量再失败（部分文本不可重试路径）；
      # stream_usage 原样挂到 StreamCompleted，缺失即 nil（= provider 未报告）。
      property stream_script : Array(Array(String))? = nil
      property stream_usage : Usage? = nil
      property stream_failures : Array(String)? = nil
      property stream_failures_after_text : Array(String)? = nil

      def stream(messages : Array(Message), &block : StreamEvent -> Nil) : Nil
        block.call(StreamStarted.new)
        sleep @delay unless @delay.total_nanoseconds.zero?
        call = @mutex.synchronize do
          @calls += 1
          @calls
        end
        if (failures = @stream_failures) && (message = failures[call - 1]?)
          block.call(StreamFailed.new(code: "fake_stream_failure", message: message,
            first_text_at: nil, retryable: true))
          return
        end
        first_text_at = nil
        chunks = @stream_script.try { |script| script[call - 1]? } || [] of String
        chunks.each do |chunk|
          next if chunk.empty?
          at = Time.instant
          first_text_at ||= at
          block.call(StreamTextDelta.new(chunk, at))
        end
        if (failures = @stream_failures_after_text) && (message = failures[call - 1]?)
          block.call(StreamFailed.new(code: "fake_stream_failure", message: message,
            first_text_at: first_text_at, retryable: true))
          return
        end
        block.call(StreamCompleted.new(@stream_usage, first_text_at))
      end

      # 已服务调用数（观测用）
      def calls : Int32
        @mutex.synchronize { @calls }
      end
    end
  end
end
