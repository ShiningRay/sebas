require "random/secure"

module Sebas
  module Channels
    module Email
      # IMAP 重连退避（§5.4）：initial → 2× → … → max 封顶，带 ±jitter 抖动。
      # 抖动是乘性比例（0.2 = ±20%），只有上界被夹到 max：抖动后的等待可以
      # 低于 initial（5s 基准 → 最低 4s），但永不越过 max。避免多账号在服务端
      # 故障后同拍重连。连接成功（SELECT 完成）后调用 reset，下次失败重新
      # 从 initial 起算。
      class ReconnectBackoff
        getter failures : Int32

        def initialize(@initial : Time::Span = 5.seconds,
                       @max : Time::Span = 60.seconds,
                       @jitter : Float64 = 0.2,
                       @random : -> Float64 = -> { Random::Secure.rand })
          raise ArgumentError.new("initial backoff must be positive") unless @initial > 0.seconds
          raise ArgumentError.new("max backoff must not be smaller than initial") if @max < @initial
          raise ArgumentError.new("jitter must be within [0, 1]") unless 0.0 <= @jitter <= 1.0
          @failures = 0
        end

        # 第 failures+1 次连续失败后的等待；每次调用递增失败计数。
        def next_delay : Time::Span
          delay = apply_jitter(base_for(@failures))
          @failures += 1
          delay
        end

        def reset : Nil
          @failures = 0
        end

        private def base_for(failures : Int32) : Time::Span
          # 移位上限防止超长连续失败把指数撑爆（2^30 × 5s 已远超 max）
          multiplier = 1_i64 << Math.min(failures, 30)
          scaled = @initial * multiplier
          scaled < @max ? scaled : @max
        end

        private def apply_jitter(base : Time::Span) : Time::Span
          factor = 1.0 + (2.0 * @random.call - 1.0) * @jitter
          delay = base * factor
          delay > @max ? @max : delay
        end
      end
    end
  end
end
