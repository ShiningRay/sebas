require "json"
require "./result"
require "../../orchestration/engine"
require "../../orchestration/run_recovery"
require "../../platform/store/store"

# `runs.replay` 语义实现（M9.2-WP4 #711，契约 orchestration-write-commands.md §3.10）。
#
# 整 run 重放：新 run id 形状 `<orig>:replay:<n>`，从 phase 0 重跑；memo 按新
# run id 天然空，副作用唯一防线是 idempotency_key（`${trigger.event_id}` 用原
# run 的 trigger event 展开）。前置：原 run 必须终态；outcome_unknown 先由
# RunRecovery 裁决；任一 effectful 动作缺 idempotency_key 即拒绝（§6.4 不许放宽）。
module Sebas
  module Admin
    module Service
      class RunReplayWriter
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

          attempt = @store.intents_with_prefix("#{run_id}:replay:").size + 1
          new_run_id = "#{run_id}:replay:#{attempt}"
          trigger_event_id = ::Sebas::Orchestration::Engine.trigger_scope_for(run_id)
          session = original_session(run_id)

          started = @engine.replay(workflow, new_run_id, run_id, attempt, trigger_event_id, session)
          if started.nil?
            return Result.new(409, nil, "run #{new_run_id} 已存在（并发重放），请重试")
          end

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
