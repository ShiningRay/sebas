module Sebas
  module Tools
    module Command
      # 命令并发闸（M8.4-WP4 #499，契约 §12-2 裁决）：超限**立即拒绝**，不排队。
      #
      # 理由：每次命令都在一次 L3 人工审批之后同步执行，排队会把审批凭证的
      # 时效与 `timeout_ms` 语义搅在一起（等槽的时间算不算命令超时），且让
      # 调用方看不到「忙」这一可重试信号。`gateway_fork` 的并发闸同样取
      # 「超限整体拒绝、不排队」口径，两者保持一致。
      #
      # `max_concurrent` 按配置热更：`CommandTool` 每次装配时按当前值取闸，
      # 这里只承载计数与 CAS，不做配置读取。
      class ConcurrencyGate
        getter limit : Int32

        def initialize(@limit : Int32)
          @active = Atomic(Int32).new(0)
        end

        # 尝试占一个槽：成功 true；已满 false（调用方据此返回 `command_busy`）。
        def try_acquire : Bool
          loop do
            current = @active.get
            return false if current >= @limit
            return true if @active.compare_and_set(current, current + 1)
          end
        end

        def release : Nil
          @active.sub(1)
        end

        def active : Int32
          @active.get
        end
      end
    end
  end
end
