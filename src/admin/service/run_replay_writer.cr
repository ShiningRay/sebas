require "json"
require "./result"
require "../../orchestration/engine"
require "../../orchestration/recovery_dispatcher"
require "../../orchestration/run_recovery"
require "../../platform/store/store"

# `runs.replay` 语义实现（M9.2-WP4 #711，契约 orchestration-write-commands.md §3.10）。
#
# 整 run 重放：新 run id 形状 `<orig>:replay:<n>`，从 phase 0 重跑；memo 按新
# run id 天然空，副作用唯一防线是 idempotency_key（`${trigger.event_id}` 用原
# run 的 trigger event 展开）。前置：原 run 必须终态；outcome_unknown 先由
# RunRecovery 裁决；任一 effectful 动作缺 idempotency_key 即拒绝（§6.4 不许放宽）。
#
# 手工 replay 互斥（M10-WP3 #831，unattended-recovery.md §8「到期扫描、崩溃恢复
# 与手工 replay 共用恢复服务及原子 claim；同一记录只有一个执行者」）：原 Run 锚
# 定的恢复记录存在且可认领时，手工 replay 先经 claim_run_recovery_manual 认领
# 再开始——claimed（他者持有）与 waiting_user（须先补凭据 resume）直接拒绝；
# 认领成功而派发冲突则原态回退。派发后记录回 retry_wait 短周期 watch，由
# RecoveryDispatcher 谱系对账跟踪本次（手工）Attempt 的终局。
module Sebas
  module Admin
    module Service
      class RunReplayWriter
        # 手工执行者身份与认领租约（与自动派发同型；只覆盖「认领 + 创建」窗口，
        # Attempt 执行期不持锁——谱系在途检测自动防并发双派发）。
        MANUAL_WORKER_PREFIX = "manual-replay:"
        MANUAL_CLAIM_TTL     = 60.seconds

        # 一次成功认领的回退凭据：记录 id + 认领前状态 + retry_wait 原到期。
        private record RecoveryClaim, id : String, prior_state : String, prior_due : String?

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @engine : ::Sebas::Orchestration::Engine,
                       @ledger : (String, String, String -> Nil)? = nil)
        end

        def replay(run_id : String, operator : String) : Result
          return Result.invalid("run_id is required") if run_id.empty?

          status = @store.task_status?(run_id)
          return Result.new(404, nil, "run not found: #{run_id}") if status.nil?

          # 前置①：outcome_unknown（副作用未知）→ precondition_failed，须先人工复核。
          outcome = ::Sebas::Orchestration::RunRecovery.outcome_of(status, @store.task_result(run_id))
          if outcome == ::Sebas::Orchestration::RunOutcome::OutcomeUnknown
            return Result.new(412, nil, "run #{run_id} outcome_unknown：副作用未知，须先由 RunRecovery 裁决")
          end

          # 前置②：原 run 必须终态（interrupted 是待恢复态，先由 RunRecovery 处理）。
          unless ::Sebas::Platform::Store::TERMINAL_RUN_STATUSES.includes?(status)
            return Result.new(409, nil, "run #{run_id} is #{status}: replay requires a terminal run")
          end
          if status == "interrupted"
            return Result.new(409, nil, "run #{run_id} 尚未裁决（interrupted）：先由 RunRecovery 处理再重放")
          end

          workflow_id = run_id.split(":")[1]? || ""
          workflow = @engine.workflows[workflow_id]?
          return Result.new(412, nil, "workflow #{workflow_id} 未注册，无法重放") if workflow.nil?

          # 前置③：effectful 动作必须带非空 idempotency_key（契约 §6.4 硬约束）。
          missing = workflow.actions.select { |a| a.replay == "effectful" && a.idempotency_key.empty? }.map(&.id)
          unless missing.empty?
            return Result.new(412, nil,
              "effectful actions without idempotency_key: #{missing.join(", ")}；不能重放（副作用无法去重）")
          end

          # 前置④（M10-WP3 #831）：恢复记录互斥认领——同一记录只有一个执行者。
          worker = "#{MANUAL_WORKER_PREFIX}#{System.hostname}:#{Process.pid}"
          now = ::Time.utc
          claims = claim_recoveries(run_id, workflow, worker, now)
          return claims if claims.is_a?(Result) # 互斥拒绝（409）

          # 编号取确定性空闲号（M10-WP3 #831 与自动恢复共用：跳过既有任务与
          # 孤儿意向，两侧不打架，§8「确定性 id 和回读对账」）。
          new_run_id, attempt = @store.next_run_replay_id(run_id)
          trigger_event_id = ::Sebas::Orchestration::Engine.trigger_scope_for(run_id)
          session = original_session(run_id)

          started = @engine.replay(workflow, new_run_id, run_id, attempt, trigger_event_id, session)
          if started.nil?
            restore_claims(claims.as(Array(RecoveryClaim)), worker, now)
            return Result.new(409, nil, "run #{new_run_id} 已存在（并发重放），请重试")
          end
          handoff_claims(claims.as(Array(RecoveryClaim)), worker, now)

          @ledger.try(&.call(run_id, "run.replay_requested",
            %({"replay_run_id": #{new_run_id.to_json}, "attempt": #{attempt}, "operator": #{operator.to_json}})))
          @ledger.try(&.call(new_run_id, "run.replay_started",
            %({"replay_of": #{run_id.to_json}, "attempt": #{attempt}})))

          Result.ok({
            "run_id"    => JSON::Any.new(new_run_id),
            "replay_of" => JSON::Any.new(run_id),
            "attempt"   => JSON::Any.new(attempt.to_i64),
            "status"    => JSON::Any.new("started"),
          })
        end

        # ---- 恢复记录互斥（M10-WP3 #831）----

        # 原 Run 锚定（Attempt 上的手工 replay 同样回挂原 Run 的恢复记录）。
        private def recovery_anchor(run_id : String) : String
          ::Sebas::Orchestration::RecoveryDispatcher.original_run_id(run_id)
        end

        # 认领 run_id 恢复域内的全部活动记录：任一记录被他人持有（claimed）或
        # 处于 waiting_user（须先 resume）即整体拒绝；其余活动态逐条认领，任一
        # 认领失败（并发被抢）同样拒绝。返回 Array(RecoveryClaim) = 已认领清单；
        # 返回 Result = 互斥拒绝。
        private def claim_recoveries(run_id : String, workflow : ::Sebas::Orchestration::DSL::Workflow,
                                     worker : String, now : ::Time) : Array(RecoveryClaim) | Result
          anchor = recovery_anchor(run_id)
          # 谱系在途即拒绝（§8「同一记录只有一个执行者」）：自动 Attempt 或既有
          # replay 尚未终态时，手工 replay 不再创建并发执行者（认领窗口与派发
          # 窗口的竞争由下方记录认领兜底）。
          lineage = @store.attempt_runs(anchor)
          if lineage.any? { |attempt_row| !::Sebas::Platform::Store::TERMINAL_RUN_STATUSES.includes?(attempt_row.status) }
            return Result.new(409, nil,
              "run #{run_id} 已有在途 Attempt（自动恢复或既有 replay）：重放互斥，请稍后再试")
          end
          claimed = [] of RecoveryClaim
          workflow.actions.each do |action|
            id, _ = @store.run_recovery_identity(anchor, action.id)
            row = @store.run_recovery(id)
            next if row.nil?
            next unless ::Sebas::Platform::Store::RunRecoveryStoreMethods::ACTIVE_RECOVERY_STATES.includes?(row.state) || row.state == "claimed"
            if row.state == "claimed"
              return Result.new(409, nil,
                "run #{run_id} 的恢复记录在途（#{row.payload.action_id}）：自动恢复或他路 replay 持有中，请稍后再试")
            end
            if row.state == "waiting_user"
              return Result.new(409, nil,
                "run #{run_id} 恢复记录等待用户（#{row.payload.action_id}）：先补凭据/信息并 resume，不能直接重放")
            end
            unless @store.claim_run_recovery_manual(id, worker, MANUAL_CLAIM_TTL, now)
              return Result.new(409, nil,
                "run #{run_id} 恢复记录认领失败（#{row.payload.action_id}）：并发执行者竞争，请重试")
            end
            claimed << RecoveryClaim.new(id, row.state, row.due_at)
          end
          claimed
        end

        # 派发成功：记录回 retry_wait 短周期 watch——RecoveryDispatcher 谱系对账
        # 跟踪本次（手工）Attempt 终局（成功收口 / 失败续裁决），不与自动派发并发。
        private def handoff_claims(claims : Array(RecoveryClaim), worker : String, now : ::Time) : Nil
          claims.each do |claim|
            @store.settle_run_recovery(claim.id, worker, "retry_wait",
              (now + ::Sebas::Orchestration::RecoveryDispatcher::WATCH_INTERVAL).to_rfc3339)
          end
        rescue
          nil # handoff 失败由租约过期回收重扫兜底（回退窗口已过，不掩盖派发成功）
        end

        # 派发冲突（engine.replay 撞既有 intent）：认领的记录原态回退（重试语义
        # 不吞用户状态——needs_attention/reconciling 回原态，retry_wait 回原到期）。
        private def restore_claims(claims : Array(RecoveryClaim), worker : String, now : ::Time) : Nil
          claims.each do |claim|
            if claim.prior_state == "retry_wait"
              @store.settle_run_recovery(claim.id, worker, "retry_wait",
                claim.prior_due || now.to_rfc3339)
            else
              @store.settle_run_recovery(claim.id, worker, claim.prior_state, nil, now.to_rfc3339)
            end
          end
        end

        # 沿用原 run 冻结的 ctx_session（契约 §3.10），缺省 orchestration 会话。
        private def original_session(run_id : String) : String
          raw = @store.task_payload(run_id)
          return "agent:main:engine:orchestration" if raw.nil?
          parsed = JSON.parse(raw)
          parsed["session"]?.try(&.as_s?) || "agent:main:engine:orchestration"
        rescue
          "agent:main:engine:orchestration"
        end
      end
    end
  end
end
