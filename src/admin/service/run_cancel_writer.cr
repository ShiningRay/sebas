require "json"
require "./result"
require "../../orchestration/run_cancellations"
require "../../orchestration/run_recovery"
require "../../platform/store/store"

# `runs.cancel` 语义实现（M9.2-WP3 #710，契约 orchestration-write-commands.md §3.9）。
#
# 协作式为主：登记进程内取消标记 + ledger `run.cancel_requested`，由执行循环
# 在动作边界落终态 `stopped` 并记 `run.cancelled`。`force:true` 第二档只在
# 长动作迟迟不停时由人显式触发：按 `RunRecovery` 的 fail-closed 路径标
# `outcome_unknown` + ledger `run.cancel_forced`，回执明写副作用未知。
module Sebas
  module Admin
    module Service
      class RunCancelWriter
        # 已终态词：重复取消是 no-op，直接回当前状态（幂等）。outcome_unknown
        # 的 run 状态仍是 running（由 RunRecovery 裁决），不在此列。
        TERMINAL = %w[done failed stopped cancelled]

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @cancellations : ::Sebas::Orchestration::RunCancellations,
                       @ledger : (String, String, String -> Nil)? = nil)
        end

        def cancel(run_id : String, force : Bool) : Result
          return Result.invalid("run_id is required") if run_id.empty?

          status = @store.task_status?(run_id)
          return Result.new(404, nil, "run not found: #{run_id}") if status.nil?

          # 已终态：幂等回执当前状态，不登记标记、不写账本。
          if TERMINAL.includes?(status)
            return Result.ok({"run_id"  => JSON::Any.new(run_id),
                              "status"  => JSON::Any.new(status),
                              "already" => JSON::Any.new("terminal")})
          end

          force ? force_cancel(run_id) : cooperative_cancel(run_id)
        end

        # 协作式：登记标记。重复请求仍返回 ok（幂等），但不再重复记账。
        private def cooperative_cancel(run_id : String) : Result
          newly = @cancellations.request(run_id)
          @ledger.try(&.call(run_id, "run.cancel_requested", %({"mode": "cooperative"}))) if newly
          Result.ok({"run_id" => JSON::Any.new(run_id),
                     "status" => JSON::Any.new("cancel_requested"),
                     "mode"   => JSON::Any.new("cooperative"),
                     "note"   => JSON::Any.new("当前动作允许跑完；下一个动作边界不再开始新动作，终态落 stopped")})
        end

        # 强制档：fail-closed 标 outcome_unknown。任务状态保持运行态，由
        # RunRecovery 在重启/下一检查点裁决（不覆写、不静默重试）。
        private def force_cancel(run_id : String) : Result
          review = ::Sebas::Orchestration::RunRecovery::Review.new(
            ["forced cancel requested before action boundary; in-flight side effects unknown"],
            [] of String, [] of String
          )
          begin
            @store.record_run_outcome_unknown(
              run_id, ::Sebas::Orchestration::RunRecovery.unknown_result(review)
            )
          rescue ex : ::Sebas::Platform::Store::StoreError
            return Result.failure("run #{run_id} 无法标 outcome_unknown：#{ex.message}", 409)
          end
          @ledger.try(&.call(run_id, "run.cancel_forced", %({"mode": "forced"})))
          Result.ok({"run_id"          => JSON::Any.new(run_id),
                     "status"          => JSON::Any.new("outcome_unknown"),
                     "mode"            => JSON::Any.new("forced"),
                     "outcome_unknown" => JSON::Any.new(true),
                     "note"            => JSON::Any.new("相位副作用未知，需 RunRecovery 复核")})
        end
      end
    end
  end
end
