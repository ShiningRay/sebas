require "../channels/base"
require "../platform/store/store"
require "../log"

# NotificationDelivery 投递面（M5.2-WP3，commitments-calendar-integration.md
# §3.3 提醒纪律 + §6.4 失败与隐私）：
#
# 职责：把评估器产出的 scheduled 投递经 `ChannelAdapter#send(peer, content,
# idempotency_key)` 送出并落 `message_id`；七态迁移（DELIVERY_TRANSITIONS，
# store 层表驱动 + guarded UPDATE）；重试与提醒预算（reminder.escalate_budget
# 即剩余重试次数，失败递减，耗尽 → expired）。
#
# 关键口径（卡面）：投递可追踪、可失败、可过期，**且不污染 Commitment 状态**
# ——本面不触碰 commitments 行；渠道失败（无 adapter/发送错误）标 `unknown`
# 或 `expired`，不存在 completed 态（投递结果不反推承诺完成，完成判定归
# 评估器）。发送后异常（结果不确定）→ unknown，不盲目重试（§3.3「结果未知」）。
#
# adapter 由调用方注入（Channels::Registry.resolve 产出；spec 用假 adapter），
# 本面不做渠道解析与时钟——now 由调用方显式传入（clock 注入口径，#348）。
module Sebas
  module Orchestration
    module Delivery
      Log = ::Sebas::Log.for("orchestration.delivery")

      # 投递裁决（纯函数：按 SendResult 与剩余预算定迁移去向）
      #
      #   adapter 缺失          → unknown（结果未知，fail-closed 不标完成）
      #   send 成功             → sent（message_id/sent_at 落列）
      #   send 失败且预算 > 0   → retry（保持 scheduled，预算递减后重投）
      #   send 失败且预算 == 0  → expired（重试预算耗尽）
      #   send 抛异常（不走本函数，Dispatcher 捕获）→ unknown（结果不确定，不盲目重试）
      def self.decide(result : ::Sebas::Channels::SendResult?, remaining_budget : Int32) : Symbol
        return :unknown if result.nil? # 无 adapter：投递结果未知
        return :sent if result.ok?
        remaining_budget > 0 ? :retry : :expired
      end

      # 渠道投递执行器（副作用面；adapter/now 显式注入）
      #
      # 返回投递后的 delivery 状态：sent / retry / expired / unknown。
      # 重试语义：保持 scheduled + reminder 预算递减（调用方按返回的 :retry
      # 决定何时再次 dispatch——本面不做定时重试，触发归 M5.2 后续接线）。
      class Dispatcher
        getter store : ::Sebas::Platform::Store::Store

        def initialize(@store : ::Sebas::Platform::Store::Store)
        end

        def dispatch(delivery_id : String, adapter : ::Sebas::Channels::ChannelAdapter?,
                     peer : String, content : String, idempotency_key : String, now : Time) : Symbol
          delivery = @store.delivery(delivery_id)
          unless delivery.state == "scheduled"
            raise ::Sebas::Platform::Store::StoreError.new(
              "投递 #{delivery_id} 处于 #{delivery.state}，仅 scheduled 可发送")
          end
          reminder = @store.reminder?(delivery.reminder_id)
          budget = reminder.try(&.escalate_budget) || 0

          result = adapter.try(&.send(peer, content, idempotency_key))
          outcome = ::Sebas::Orchestration::Delivery.decide(result, budget)

          case outcome
          when :sent
            sent = result
            if sent # decide :sent 蕴含 result.ok?（非 nil）
              @store.mark_delivery_sent!(delivery_id, sent.message_id, now.to_rfc3339)
              Log.info { "投递 #{delivery_id} 已发送（message_id=#{sent.message_id || "none"}）" }
            end
          when :retry
            remaining = @store.consume_reminder_budget!(delivery.reminder_id)
            Log.warn { "投递 #{delivery_id} 发送失败进入重试（预算剩余 #{remaining}）：#{result.try(&.error)}" }
          when :expired
            @store.transition_delivery!(delivery_id, "scheduled", "expired")
            Log.warn { "投递 #{delivery_id} 重试预算耗尽，置 expired" }
          else # :unknown
            @store.transition_delivery!(delivery_id, "scheduled", "unknown")
            Log.warn { "投递 #{delivery_id} 结果未知，置 unknown（不盲目重试，待人工/回执复核）" }
          end
          outcome
        rescue ex : ::Sebas::Platform::Store::StoreError
          raise ex # 守卫拒绝（状态已变等）原样上抛
        rescue ex : ::Exception
          # send 抛异常（渠道崩溃/网络中断）：结果不确定 → unknown，不盲目重试
          @store.transition_delivery!(delivery_id, "scheduled", "unknown")
          Log.warn(exception: ex) { "投递 #{delivery_id} 渠道异常，置 unknown" }
          :unknown
        end

        # 用户侧确认（渠道回执/管理面）：sent → seen → actioned；guarded 迁移，
        # 不触碰 commitments 行（投递结果不污染承诺状态，§3.3）。
        def acknowledge(delivery_id : String, from : String, to : String, now : Time) : Nil
          raise ::Sebas::Platform::Store::StoreError.new(
            "确认迁移 #{from}→#{to} 不在七态迁移表") unless @store.valid_delivery_transition?(from, to)
          @store.transition_delivery!(delivery_id, from, to, now.to_rfc3339)
        end
      end
    end
  end
end
