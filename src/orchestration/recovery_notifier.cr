require "json"
require "./ledger"
require "../channels/base"
require "../platform/store/store"
require "../log"

# 恢复通知器（M10-WP4 #832，unattended-recovery.md §10）：只在四类迁移通知
# ——进入 waiting_user、无法自动对账、预算耗尽、deadline 风险；同一目标同一
# 原因去重（账本 recovery.notify 尾条 reason 比对），状态变化才更新。
#
# 通知投递面：deliver 注入（gateway 绑定 message.send 到来源会话——run 的
# ctx_session 五段键含 channel/account/peer 时可解析出站目标；cron/engine 会话
# 无出站目标则仅账本留痕）。Delivery 失败只影响通知本身：不改变恢复记录与
# Run 状态（§10「Delivery 的结果不反推目标完成」）。
module Sebas
  module Orchestration
    class RecoveryNotifier
      Log = ::Sebas::Log.for("orchestration.recovery_notify")

      # 通知原因闭集（§10 四类；payload 键与账本 reason 同名）
      REASONS = %w[waiting_user reconcile_unavailable budget_exhausted deadline_risk]

      record Notice, original_run_id : String, recovery_id : String, reason : String,
        message : String, ctx_session : String?

      getter store : ::Sebas::Platform::Store::Store

      def initialize(@store : ::Sebas::Platform::Store::Store,
                     @ledger : Ledger? = nil,
                     @deliver : Proc(Notice, ::Sebas::Channels::SendResult)? = nil)
      end

      # 迁移通知入口：同因去重后落账本（审计与去重同源）并尝试投递。
      # 返回 true = 实际发出（含账本）；false = 同因去重跳过。
      def notify(original_run_id : String, recovery_id : String, reason : String,
                 message : String, ctx_session : String?, now : Time) : Bool
        unless REASONS.includes?(reason)
          Log.warn { "recovery notify skipped: unknown reason #{reason}" }
          return false
        end
        return false if duplicated?(original_run_id, reason)

        payload = %({"reason": #{reason.to_json}, "recovery_id": #{recovery_id.to_json}, "message": #{message.to_json}})
        @ledger.try(&.append(original_run_id, "recovery.notify", payload))

        notice = Notice.new(original_run_id, recovery_id, reason, message, ctx_session)
        deliver(notice)
        true
      rescue ex
        # 通知任何失败只影响通知本身——不改变恢复记录与 Run 状态（§10）
        Log.error(exception: ex) { "recovery notify failed: #{original_run_id} (#{reason})" }
        false
      end

      # 同因去重（§10「同一目标同一原因只产生一条活动通知；状态变化才允许
      # 更新」）：该目标最近一条 recovery.notify 的 reason 与本次相同 → 跳过。
      private def duplicated?(original_run_id : String, reason : String) : Bool
        ledger = @ledger
        return false unless ledger
        ledger.replay(original_run_id).reverse_each do |entry|
          next unless entry.kind == "recovery.notify"
          last_reason = JSON.parse(entry.payload)["reason"]?.try(&.as_s?)
          return last_reason == reason
        end
        false
      rescue
        false # 账本读取异常按未去重处理（宁可重发不可漏发，fail-open 限于通知面）
      end

      # 投递：出站目标可解析（来源会话五段键）且注入了 deliver 才发渠道；
      # 失败只记日志。
      private def deliver(notice : Notice) : Nil
        deliver_fn = @deliver
        return unless deliver_fn
        target = outbound_target(notice.ctx_session)
        return unless target
        channel, account, peer = target
        result = deliver_fn.call(notice)
        unless result.ok?
          Log.warn { "recovery notify delivery failed (#{channel}/#{account} → #{peer}): #{result.error}；不污染目标与 Run" }
        end
      rescue ex
        Log.error(exception: ex) { "recovery notify delivery raised；不污染目标与 Run" }
      end

      # 五段会话键 → 出站三元组；engine/orchestration 内部会话（第二段为
      # engine 等）无外部收件人 → nil（仅账本留痕）。
      private def outbound_target(ctx_session : String?) : {String, String, String}?
        return if ctx_session.nil? || ctx_session.empty?
        parts = ctx_session.split(":")
        return unless parts.size >= 5
        agent = parts[0]
        account = parts[2]
        channel = parts[3]
        peer = parts[4...].join(":")
        return if agent == "engine" || channel == "orchestration" || peer.empty?
        {channel, account, peer}
      end
    end
  end
end
