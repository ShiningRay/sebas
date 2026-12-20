require "json"
require "./result"
require "../../orchestration/engine"
require "../../orchestration/recovery_dispatcher"
require "../../orchestration/recovery_decision"
require "../../platform/store/store"

# recoveries.resume / retry / skip / cancel 语义实现（M10-WP4 #832，
# unattended-recovery.md §10「写面……全部经同一恢复服务、鉴权和 guarded
# transition」）。IPC/HTTP 双入口共用本服务，展示层不直连 SQLite。
#
# 语义：
# - resume：waiting_user → retry_wait（due=now）→ 派发 Attempt（§9「条件满足
#   后从原记录继续」；用户权威绕过 decide 的 needs_user 弹回，派发前置复核
#   ——effectful 缺键/fork 原语——仍生效）。
# - retry：needs_attention / retry_wait / reconciling → 认领派发 Attempt
#   （needs_attention 的用户 retry 语义，§5 离开条件）。
# - skip：活动态 → skipped（跳过该动作恢复；skip 不伪报原 Run 成功）。
# - cancel：活动态 → superseded（取消整个恢复）。
# 互斥：Attempt 在途（claimed 被他者持有）一律拒绝；skip/cancel 不作用于
# 在途记录。终态记录幂等拒绝（不得再自动派发，也不得二次处置）。
# 审计：全部动作落原 Run 账本（operator 记入载荷）。
module Sebas
  module Admin
    module Service
      class RecoveryWriteService
        # 用户命令 worker 身份与认领租约（与 RunReplayWriter 手工路径同型）
        USER_WORKER_PREFIX = "user-cmd:"
        USER_CLAIM_TTL     = 60.seconds

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @engine : ::Sebas::Orchestration::Engine,
                       @dispatcher : ::Sebas::Orchestration::RecoveryDispatcher,
                       @ledger : ::Sebas::Orchestration::Ledger? = nil)
        end

        # resume：仅 waiting_user（§9——补凭据/信息补齐后的显式继续）。
        def resume(recovery_id : String, operator : String) : Result
          now = @dispatcher.now
          row = require_active(recovery_id, "resume")
          return row unless row.is_a?(::Sebas::Platform::Store::RunRecoveryRow)
          unless row.state == "waiting_user"
            return Result.new(409, nil,
              "recovery #{recovery_id} 处于 #{row.state}：resume 仅适用于 waiting_user（凭据/信息补齐后）")
          end
          unless @store.resume_run_recovery(recovery_id, now.to_rfc3339)
            return Result.new(409, nil, "recovery #{recovery_id} resume 竞态失败：状态已变化，请重试")
          end
          audit(row.payload.original_run_id, "recovery.resumed", recovery_id, operator)
          finish_dispatch(recovery_id, row.payload.original_run_id, operator, now)
        end

        # retry：needs_attention / retry_wait / reconciling → 派发 Attempt。
        def retry(recovery_id : String, operator : String) : Result
          now = @dispatcher.now
          row = require_active(recovery_id, "retry")
          return row unless row.is_a?(::Sebas::Platform::Store::RunRecoveryRow)
          unless %w[needs_attention retry_wait reconciling].includes?(row.state)
            return Result.new(409, nil,
              "recovery #{recovery_id} 处于 #{row.state}：retry 仅适用于 needs_attention/retry_wait/reconciling")
          end
          audit(row.payload.original_run_id, "recovery.retry_requested", recovery_id, operator)
          finish_dispatch(recovery_id, row.payload.original_run_id, operator, now)
        end

        # skip：活动态 → skipped（终态；后续不得再自动派发——到期扫描只取
        # retry_wait/claimed 过期，终态行天然不可达）。
        def skip(recovery_id : String, operator : String) : Result
          terminate(recovery_id, operator, "skipped")
        end

        # cancel：活动态 → superseded（取消整个恢复；不伪报原 Run 成功）。
        def cancel(recovery_id : String, operator : String) : Result
          terminate(recovery_id, operator, "superseded")
        end

        private def terminate(recovery_id : String, operator : String, to : String) : Result
          row = require_active(recovery_id, to)
          return row unless row.is_a?(::Sebas::Platform::Store::RunRecoveryRow)
          if row.state == "claimed"
            return Result.new(409, nil,
              "recovery #{recovery_id} 在途（Attempt 执行中）：终态处置请在 Attempt 终局后重试")
          end
          unless ::Sebas::Orchestration::RecoveryDecision.valid_transition?(row.state, to)
            return Result.new(409, nil,
              "recovery #{recovery_id} 状态迁移 #{row.state}→#{to} 不在状态机闭集")
          end
          unless @store.transition_run_recovery(recovery_id, row.state, to)
            return Result.new(409, nil, "recovery #{recovery_id} 状态已变化（并发处置竞争），请重试")
          end
          audit(row.payload.original_run_id, "recovery.#{to}", recovery_id, operator)
          Result.ok({
            "recovery_id" => JSON::Any.new(recovery_id),
            "status"      => JSON::Any.new(to),
            "ok"          => JSON::Any.new(true),
          })
        end

        # 活动记录前置：404（不存在/已清 payload）或返回行。
        private def require_active(recovery_id : String, action : String) : ::Sebas::Platform::Store::RunRecoveryRow | Result
          row = @store.run_recovery(recovery_id)
          return Result.new(404, nil, "recovery not found: #{recovery_id}") if row.nil?
          row
        end

        # resume/retry 共用尾段：经派发器用户命令入口派发 Attempt，并映射
        # 状态符号为 HTTP 语义。
        private def finish_dispatch(recovery_id : String, orig : String,
                                    operator : String, now : ::Time) : Result
          outcome = @dispatcher.dispatch_user_command(recovery_id, operator, now)
          case outcome
          when :dispatched
            Result.ok({
              "recovery_id" => JSON::Any.new(recovery_id),
              "status"      => JSON::Any.new("dispatched"),
              "ok"          => JSON::Any.new(true),
            })
          when :in_flight
            Result.new(409, nil, "recovery #{recovery_id} 已有在途 Attempt：重复 #{operator} 不产生并发执行")
          when :blocked
            Result.new(409, nil, "recovery #{recovery_id} 派发被前置复核拒绝（缺幂等键/编排原语/原 Run 非失败终态），记录转 needs_attention")
          when :workflow_unregistered
            Result.new(412, nil, "workflow 未注册，无法派发恢复 Attempt")
          when :not_found
            Result.new(404, nil, "recovery not found: #{recovery_id}")
          when :conflict
            Result.new(409, nil, "recovery #{recovery_id} Attempt id 冲突：已回 watch 对账，请重试")
          else
            Result.new(500, nil, "recovery #{recovery_id} 派发失败：见服务日志")
          end
        end

        private def audit(run_id : String, kind : String, recovery_id : String, operator : String) : Nil
          @ledger.try(&.append(run_id, kind,
            %({"recovery_id": #{recovery_id.to_json}, "operator": #{operator.to_json}})))
        end
      end
    end
  end
end
