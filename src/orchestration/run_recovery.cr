require "./dsl/dsl"

# Run 恢复层（M5.1-WP4，commitments-calendar-integration.md §5.3 职责分离：
# Run = 实际检查或执行；效应幂等和结果恢复）。
#
# 职责：中断 run 的恢复裁决与 Run 结果三态（成功/失败/outcome_unknown）判定。
# 纯函数——memo 值由调用方注入，不做 IO；副作用集中在 engine.cr（恢复续跑、
# outcome_unknown 标记与账本留痕）。复用既有执行基座，不另起炉灶：提交级
# intent 幂等、phase checkpoint、tasks/leases 与 memo 三层不动，只在恢复
# 入口加裁决（time-semantics-storage.md §4：Run/ledger 复用既有四件，无新表）。
#
# 关键语义（卡面验收）：memo "running" = 「效应可能已发生」——effectful 动作
# 中断后不自动重放（outcome_unknown 走人工/下一检查点复核）；仅显式 replay:
# "safe" 的动作允许自动重跑（design.md §7.3 工具级二分，未标注一律不重跑）。
module Sebas
  module Orchestration
    # Run 结果三态（卡面范围②）：Success/Failed 由任务终态承载；
    # OutcomeUnknown = 执行中途被打断、副作用结果未知——不得盲目重试。
    enum RunOutcome
      Success
      Failed
      OutcomeUnknown
    end

    # 动作恢复四态（memo 恢复态分类）：
    # Unattempted = 无 memo，效应未开始，重放安全；
    # Completed = memo done:…，已完成，重放跳过；
    # Failed = memo failed:…，确定性失败（非崩溃，上层重试语义不变）；
    # Interrupted = memo running（或其它非终态值），执行中途被打断，结果未知。
    enum ActionRecovery
      Unattempted
      Completed
      Failed
      Interrupted
    end

    module RunRecovery
      # 恢复裁决（review_run 产物）：unknown_effects 非空 → 不得自动续跑。
      record Review,
        unknown_effects : Array(String),  # effectful 中断——结果未知，禁自动重放
        interrupted_safe : Array(String), # safe 中断——可自动重跑（§7.3 二分）
        failed_actions : Array(String) do # 确定性失败——留痕后随恢复重跑即再失败收口
        def resumable? : Bool
          unknown_effects.empty?
        end
      end

      # replay 二分（design.md §7.3）：仅显式 "safe" 允许自动重跑；
      # ""（未标注）与 "effectful" 一律不重跑——未标注从严。
      def self.replayable?(replay : String) : Bool
        replay == "safe"
      end

      # memo 恢复态分类：done:/failed: 前缀为终态；running 与其它非空值为中断
      # （未知前缀按中断从严处理，fail-closed）。
      def self.classify_action(memo : String?) : ActionRecovery
        return ActionRecovery::Unattempted if memo.nil? || memo.empty?
        return ActionRecovery::Completed if memo.starts_with?("done:")
        return ActionRecovery::Failed if memo.starts_with?("failed:")
        ActionRecovery::Interrupted
      end

      # 中断 run 的恢复裁决：逐动作按 memo 分类。
      # effectful 中断 → 禁自动续跑（outcome_unknown 复核路径，验收②）；
      # 仅 safe 中断 / 未开始 / 已完成 → 可续跑。
      def self.review_run(run_id : String, actions : Array(DSL::Action),
                          memo_lookup : String -> String?) : Review
        unknown = [] of String
        safe_interrupted = [] of String
        failed = [] of String
        actions.each do |action|
          case classify_action(memo_lookup.call("action:#{run_id}:#{action.id}"))
          when .interrupted?
            (replayable?(action.replay) ? safe_interrupted : unknown) << action.id
          when .failed?
            failed << action.id
          else # Unattempted / Completed：恢复期无需登记
          end
        end
        Review.new(unknown, safe_interrupted, failed)
      end

      # outcome_unknown 标记 JSON（任务 result 字段）：结构化复核入口——
      # 管理面/下一检查点按 outcome 键识别待复核 run，清单供人工定位。
      def self.unknown_result(review : Review) : String
        {
          outcome:        "outcome_unknown",
          pending_review: {
            unknown_effects:  review.unknown_effects,
            interrupted_safe: review.interrupted_safe,
            failed_actions:   review.failed_actions,
          },
        }.to_json
      end

      # Run 结果三态读回：done/failed 终态直判；result 的 outcome 键补
      # outcome_unknown（复核放行后续跑，终态会覆写标记——三态以最终任务
      # 状态为准）。running/interrupted 且无标记 → nil（结果未定）。
      def self.outcome_of(status : String, result : String?) : RunOutcome?
        return RunOutcome::Success if status == "done"
        return RunOutcome::Failed if status == "failed"
        marker = result.try { |raw| JSON.parse(raw)["outcome"]?.try(&.as_s?) }
        marker == "outcome_unknown" ? RunOutcome::OutcomeUnknown : nil
      rescue
        nil # result 非结构化 JSON（历史自由文本）：无 outcome 键即未定
      end
    end
  end
end
