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

      # 已服务调用数（观测用）
      def calls : Int32
        @mutex.synchronize { @calls }
      end
    end
  end
end
