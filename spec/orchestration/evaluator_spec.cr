require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/evaluator"
require "../../src/platform/store/store"

EV_NOW = ::Time.utc(2026, 12, 1, 9, 0, 0)

def ev_commitment(id : String, state : String = "active", due_at : String? = nil,
                  prepare_window : String? = nil, plan_version : Int32 = 1,
                  paused : Bool = false) : ::Sebas::Platform::Store::CommitmentRow
  ::Sebas::Platform::Store::CommitmentRow.new(
    id: id, outcome: "完成搬家准备", source: "用户原话", owner: "user", state: state,
    due_at: due_at, prepare_window: prepare_window, due_wall: nil, due_tz: nil,
    completion_condition: "condition met", followup_policy: nil, remind_policy: nil,
    plan_version: plan_version, paused: paused, missing_fields: nil, clarify_by: nil,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: EV_NOW.to_rfc3339, updated_at: EV_NOW.to_rfc3339
  )
end

def ev_input(c : ::Sebas::Platform::Store::CommitmentRow, reason : String,
             version : Int64, condition : String? = nil,
             last : ::Sebas::Platform::Store::CheckpointRow? = nil,
             now : Time = EV_NOW, version_delivered : Bool = false) : ::Sebas::Orchestration::CommitmentEvaluator::Input
  ::Sebas::Orchestration::CommitmentEvaluator::Input.new(
    commitment: c, reason: reason, context_version: version, condition: condition,
    last: last, now: now, version_delivered: version_delivered
  )
end

def ev_checkpoint(commitment_id : String, reason : String, version : Int64,
                  result : String = "silent") : ::Sebas::Platform::Store::CheckpointRow
  ::Sebas::Platform::Store::CheckpointRow.new(
    id: ::Sebas::Orchestration::CommitmentEvaluator.checkpoint_id(commitment_id, reason, version),
    commitment_id: commitment_id, reason: reason, condition: nil,
    context_version: version, result: result, next_action: nil,
    evaluated_at: EV_NOW.to_rfc3339
  )
end

def ev_tmp_store
  dir = Path[Dir.tempdir, "sebas-evaluator-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

EV_EVAL   = ::Sebas::Orchestration::CommitmentEvaluator
EV_ACTION = ::Sebas::Orchestration::EvalAction
EV_ESC    = ::Sebas::Orchestration::Escalation

module Sebas
  describe "commitment evaluator (M5.2-WP1)" do
    it "五选一：终态收口 / 暂候 / 静默 / 重排 / 审批 / 行动（§5.3）" do
      EV_EVAL.evaluate(ev_input(ev_commitment("c1", state: "completed"), "time_due", 1_i64))
        .action.should eq(::Sebas::Orchestration::EvalAction::Close)
      EV_EVAL.evaluate(ev_input(ev_commitment("c2", paused: true), "time_due", 1_i64))
        .action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      last = ev_checkpoint("c3", "time_due", 1_i64)
      EV_EVAL.evaluate(ev_input(ev_commitment("c3"), "time_due", 1_i64, last: last))
        .action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      EV_EVAL.evaluate(ev_input(ev_commitment("c4"), "external_change", 2_i64, condition: "plan_invalidated"))
        .action.should eq(::Sebas::Orchestration::EvalAction::Replan)
      EV_EVAL.evaluate(ev_input(ev_commitment("c5"), "condition_check", 2_i64, condition: "needs_user"))
        .action.should eq(::Sebas::Orchestration::EvalAction::Approve)
      EV_EVAL.evaluate(ev_input(ev_commitment("c6"), "condition_check", 2_i64, condition: "ready_to_act"))
        .action.should eq(::Sebas::Orchestration::EvalAction::Act)
    end

    it "完成条件满足：active 直接收口；不可直达态转用户确认（不越转移矩阵）" do
      EV_EVAL.evaluate(ev_input(ev_commitment("c7", state: "active"), "condition_check", 2_i64, condition: "met"))
        .action.should eq(::Sebas::Orchestration::EvalAction::Close)
      d = EV_EVAL.evaluate(ev_input(ev_commitment("c8", state: "dormant"), "condition_check", 2_i64, condition: "met"))
      d.action.should eq(::Sebas::Orchestration::EvalAction::Approve)
      d.escalation.should eq(::Sebas::Orchestration::Escalation::UserDecisionNeeded)
    end

    it "升级四条件：新事实 / 期限临近 / 计划失效 / 需用户决定" do
      d = EV_EVAL.evaluate(ev_input(ev_commitment("c9"), "condition_check", 2_i64, condition: "failed"))
      d.action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      d.escalation.should eq(::Sebas::Orchestration::Escalation::NewFact)

      near = ev_commitment("c10", due_at: EV_NOW.shift(hours: 1).to_rfc3339, prepare_window: "7200")
      d2 = EV_EVAL.evaluate(ev_input(near, "time_due", 1_i64))
      d2.action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      d2.escalation.should eq(::Sebas::Orchestration::Escalation::DeadlineNear)

      far = ev_commitment("c11", due_at: EV_NOW.shift(days: 30).to_rfc3339, prepare_window: "7200")
      EV_EVAL.evaluate(ev_input(far, "time_due", 1_i64)).action.should eq(::Sebas::Orchestration::EvalAction::Silent) # 期限未近不升级

      d3 = EV_EVAL.evaluate(ev_input(ev_commitment("c12"), "external_change", 1_i64, condition: "plan_invalidated"))
      d3.escalation.should eq(::Sebas::Orchestration::Escalation::PlanInvalidated)

      d4 = EV_EVAL.evaluate(ev_input(ev_commitment("c13"), "condition_check", 1_i64, condition: "needs_user"))
      d4.escalation.should eq(::Sebas::Orchestration::Escalation::UserDecisionNeeded)
    end

    it "新事实：上下文版本单调前进才提醒；期限临近劣先于新事实" do
      last = ev_checkpoint("c14", "time_due", 1_i64)
      d = EV_EVAL.evaluate(ev_input(ev_commitment("c14"), "time_due", 3_i64, last: last))
      d.action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      d.escalation.should eq(::Sebas::Orchestration::Escalation::NewFact)
    end

    it "验收①：无变化连续三轮零投递（同因同版本不重推）" do
      store = ev_tmp_store
      c = ev_commitment("acc1")
      store.insert_commitment(c)
      applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)

      # 首轮建立评估基线（无观察、无期限 → 静默）
      input = ev_input(c, "time_due", 1_i64)
      decision = EV_EVAL.evaluate(input)
      decision.action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      applier.apply(input, decision)

      # 连续三轮同因同版本：零投递
      3.times do
        input = ev_input(c, "time_due", 1_i64, last: store.checkpoints_for("acc1").last?)
        decision = EV_EVAL.evaluate(input)
        decision.action.should eq(::Sebas::Orchestration::EvalAction::Silent)
        delivered = applier.apply(input, decision)
        delivered.should be_false
      end
      store.pending_delivery_for("acc1").should be_nil # 零投递
      store.checkpoints_for("acc1").size.should eq(1)  # 幂等评估写：同因同版本一行
      store.close
    end

    it "验收②：有变化按升级规则各投一次（跨版本 supersede 不堆叠）" do
      store = ev_tmp_store
      due = EV_NOW.shift(hours: 1).to_rfc3339
      c = ev_commitment("acc2", due_at: due, prepare_window: "7200")
      store.insert_commitment(c)
      applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)

      # 变化 1（期限临近）：投一次
      input1 = ev_input(c, "time_due", 1_i64)
      applier.apply(input1, EV_EVAL.evaluate(input1)).should be_true
      first = store.pending_delivery_for("acc2")
      first.should_not be_nil
      first.try(&.plan_version).should eq(1)
      first_id = first.try(&.id).to_s

      # 同因同版本再评估：不重推（各投一次）——期限在窗内，调用方按投递现状
      # 注入 version_delivered=true（整改① 契约：已提醒过即去重）
      input_again = ev_input(c, "time_due", 1_i64, last: store.checkpoints_for("acc2").last?, version_delivered: true)
      EV_EVAL.evaluate(input_again).action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      applier.apply(input_again, EV_EVAL.evaluate(input_again)).should be_false

      # 变化 2（新事实，版本前进）：再投一次——新信息更新原通知（superseded 旧）
      input2 = ev_input(c, "time_due", 2_i64)
      EV_EVAL.evaluate(input2).action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      applier.apply(input2, EV_EVAL.evaluate(input2)).should be_true
      second = store.pending_delivery_for("acc2")
      second.should_not be_nil
      second.try(&.id).should eq("dlv:acc2:time_due:p1:v2")
      store.delivery(first_id).state.should eq("superseded") # 不堆叠（不变式 1）
      store.close
    end

    it "整改①：期限跨入升级窗口不受静默去重抑制；已投递后继续去重" do
      far = ev_commitment("rv1", due_at: EV_NOW.shift(days: 30).to_rfc3339, prepare_window: "7200")
      input_far = ev_input(far, "time_due", 1_i64)
      decision = EV_EVAL.evaluate(input_far)
      decision.action.should eq(::Sebas::Orchestration::EvalAction::Silent) # 窗外：静默基线
      last = ev_checkpoint("rv1", "time_due", 1_i64)

      # 时间推进进窗（due_at 近于 2h prepare_window），同版本同 reason：跨窗提醒一次
      near = ev_commitment("rv1", due_at: EV_NOW.shift(hours: 1).to_rfc3339, prepare_window: "7200")
      d2 = EV_EVAL.evaluate(ev_input(near, "time_due", 1_i64, last: last))
      d2.action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      d2.escalation.should eq(::Sebas::Orchestration::Escalation::DeadlineNear)

      # 已投递（version_delivered=true）：继续去重
      d3 = EV_EVAL.evaluate(ev_input(near, "time_due", 1_i64, last: last, version_delivered: true))
      d3.action.should eq(::Sebas::Orchestration::EvalAction::Silent)
    end

    it "整改②：副作用先行、checkpoint 收尾——评估行反映真实投递结果" do
      store = ev_tmp_store
      due = EV_NOW.shift(hours: 1).to_rfc3339
      c = ev_commitment("rv2", due_at: due, prepare_window: "7200")
      store.insert_commitment(c)
      applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)

      input = ev_input(c, "time_due", 1_i64)
      applier.apply(input, EV_EVAL.evaluate(input)).should be_true
      row = store.checkpoints_for("rv2").last?
      row.try(&.result).should eq("notified") # 投递已成功，评估行随副作用收尾

      # 幂等重放：同因同版本已投过（version_delivered=true）→ 静默且零新投递
      input_again = ev_input(c, "time_due", 1_i64, last: store.checkpoints_for("rv2").last?, version_delivered: true)
      decision_again = EV_EVAL.evaluate(input_again)
      decision_again.action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      applier.apply(input_again, decision_again).should be_false
      store.checkpoints_for("rv2").size.should eq(1) # 幂等评估写：仍一行
      store.close
    end

    it "整改③：计划版本独立前进不被旧计划投递 id 抑制" do
      store = ev_tmp_store
      due = EV_NOW.shift(hours: 1).to_rfc3339
      c1 = ev_commitment("rv3", due_at: due, prepare_window: "7200", plan_version: 1)
      store.insert_commitment(c1)
      applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)

      input_p1 = ev_input(c1, "time_due", 1_i64)
      applier.apply(input_p1, EV_EVAL.evaluate(input_p1)).should be_true
      first = store.pending_delivery_for("rv3")
      first.try(&.id).should eq("dlv:rv3:time_due:p1:v1")

      # 计划版本 1→2（上下文版本与原因不变）：新计划提醒照投，旧投递被替代
      c2 = ev_commitment("rv3", due_at: due, prepare_window: "7200", plan_version: 2)
      store.update_commitment(c2)
      input_p2 = ev_input(c2, "time_due", 1_i64)
      EV_EVAL.evaluate(input_p2).action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      applier.apply(input_p2, EV_EVAL.evaluate(input_p2)).should be_true
      store.pending_delivery_for("rv3").try(&.id).should eq("dlv:rv3:time_due:p2:v1")
      store.delivery("dlv:rv3:time_due:p1:v1").state.should eq("superseded")
      store.close
    end

    it "验收③：完成后再到点无提醒（迟到提醒为零），未决提醒与未投递关闭" do
      store = ev_tmp_store
      due = EV_NOW.shift(hours: 1).to_rfc3339
      c = ev_commitment("acc3", due_at: due, prepare_window: "7200")
      store.insert_commitment(c)
      applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)

      # 先投一次（期限临近）→ 留下未决投递与提醒
      input1 = ev_input(c, "time_due", 1_i64)
      applier.apply(input1, EV_EVAL.evaluate(input1)).should be_true
      store.pending_delivery_for("acc3").should_not be_nil
      store.pending_reminders_for("acc3").should_not be_empty

      # 完成收口：未决面全部关闭
      input_done = ev_input(c, "condition_check", 2_i64, condition: "met")
      decision_done = EV_EVAL.evaluate(input_done)
      decision_done.action.should eq(::Sebas::Orchestration::EvalAction::Close)
      applier.apply(input_done, decision_done)
      store.commitment("acc3").state.should eq("completed")
      store.pending_delivery_for("acc3").should be_nil
      store.pending_reminders_for("acc3").should be_empty

      # 再到点（下一检查点）：Close 分支，零投递（迟到提醒为零）
      later = ev_input(store.commitment("acc3"), "time_due", 3_i64, now: EV_NOW.shift(days: 1))
      again = EV_EVAL.evaluate(later)
      again.action.should eq(::Sebas::Orchestration::EvalAction::Close)
      applier.apply(later, again).should be_false
      store.pending_delivery_for("acc3").should be_nil
      store.close
    end
  end
end
