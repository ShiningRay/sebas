require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/capture"
require "../../src/orchestration/capture_clarification"
require "../../src/orchestration/evaluator"
require "../../src/orchestration/today"
require "../../src/platform/store/store"

# 承诺与提醒端到端主线（M5.3-WP4 #76，提案 §9 首闭环 1/2/4/5 条）：
# 创建 → 唤醒 → 提醒 → 静默 → 完成 → 关闭未来唤醒。产线同一链路逐段驱动：
# 一句话捕获（CommitmentCapture）→ 落库（Applier）→ 到点唤醒查询（store.
# commitments_due）→ 评估（CommitmentEvaluator，DeadlineNear 升级提醒）→
# 同因同版本静默（无变化不重推）→ 用户收口（转移矩阵入口）→ 关闭未来唤醒
# （终态排除 + 未决提醒取消 + 未投递替代，迟到提醒为零）。
E2E_NOW = ::Time.utc(2026, 12, 1, 9, 0, 0)
E2E_TZ  = ::Time::Location.load("Asia/Shanghai")

CAP = ::Sebas::Orchestration::CommitmentCapture
# 枚举成员直取常量（常量别名不展开命名空间成员，同 capture_spec 口径）
E2E_CAP_OK      = ::Sebas::Orchestration::CommitmentCapture::Status::Captured
E2E_CAP_CLARIFY = ::Sebas::Orchestration::CommitmentCapture::Status::NeedsClarification
E2E_CAP_APPLIER = ::Sebas::Orchestration::CommitmentCapture::Applier
E2E_CAP_BASIS   = ::Sebas::Orchestration::CommitmentCapture::ClarifyBasis

def e2e_store
  dir = Path[Dir.tempdir, "sebas-e2e-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def e2e_draft(result : ::Sebas::Orchestration::CommitmentCapture::Result) : ::Sebas::Orchestration::CommitmentCapture::Draft
  d = result.draft
  raise "捕获缺 draft：#{result.reason}" if d.nil?
  d
end

def e2e_eval(store : ::Sebas::Platform::Store::Store, id : String, now : ::Time,
             version : Int64 = 1_i64, condition : String? = nil,
             last : ::Sebas::Platform::Store::CheckpointRow? = nil,
             delivered : Bool = false) : ::Sebas::Orchestration::CommitmentEvaluator::Decision
  commitment = store.commitment(id)
  input = ::Sebas::Orchestration::CommitmentEvaluator::Input.new(
    commitment: commitment, reason: "time_due", context_version: version,
    condition: condition, last: last, now: now, version_delivered: delivered
  )
  decision = ::Sebas::Orchestration::CommitmentEvaluator.evaluate(input)
  applier = ::Sebas::Orchestration::CommitmentEvaluator::Applier.new(store)
  applier.apply(input, decision)
  decision
end

module Sebas
  describe "commitment e2e（M5.3-WP4 创建→唤醒→提醒→静默→完成→关闭）" do
    it "全链主线：一句话捕获到关闭未来唤醒，迟到提醒为零（提案 §9 1/2/4/5）" do
      store = e2e_store
      applier = ::Sebas::Orchestration::CommitmentCapture::Applier.new(store)

      # ① 创建：一句话捕获（会前准备带事件日期 → dormant + due/准备窗/关注时间）
      result = CAP.parse("12月20日的会议前两周帮我检查材料。", E2E_NOW, E2E_TZ)
      result.status.should eq(E2E_CAP_OK)
      applier.capture(e2e_draft(result), "cmt:e2e", E2E_NOW)
      row = store.commitment("cmt:e2e")
      row.state.should eq("dormant")
      row.source.should eq("12月20日的会议前两周帮我检查材料。")
      row.due_at.should eq("2026-12-20T01:00:00Z")
      row.prepare_window.should eq("1209600")
      row.next_wake_at.should eq("2026-12-06T01:00:00Z")

      # ② 唤醒：到点查询命中（commitments_due 以 UTC 关注时间为排序键）
      due = store.commitments_due("2026-12-06T01:00:01Z")
      due.map(&.id).should eq(["cmt:e2e"])
      # 唤醒即进提醒窗（窗口阈值 = due − prepare = 关注时刻）

      # ③ 提醒：跨入窗口（now ≥ due − prepare）→ DeadlineNear → 可追踪通知
      in_window = e2e_eval(store, "cmt:e2e", ::Time.utc(2026, 12, 19, 1, 0, 1))
      in_window.action.should eq(::Sebas::Orchestration::EvalAction::Remind)
      in_window.escalation.should eq(::Sebas::Orchestration::Escalation::DeadlineNear)
      pending = store.pending_delivery_for("cmt:e2e")
      raise "无未决投递" if pending.nil?
      pending.state.should eq("scheduled")
      # 持久 Checkpoint（§9-2：评估留痕）
      store.checkpoints_for("cmt:e2e").map(&.result).should contain("notified")

      # ④ 静默：同因同版本不重推——连续三轮零新增投递（不变式 1 单通知）
      3.times do
        again = e2e_eval(store, "cmt:e2e", ::Time.utc(2026, 12, 19, 1, 5, 0),
          last: store.checkpoints_for("cmt:e2e").last, delivered: true)
        again.action.should eq(::Sebas::Orchestration::EvalAction::Silent)
      end
      still = store.pending_delivery_for("cmt:e2e")
      still.should eq(pending) # 静默三轮：同一投递未被替代

      # ⑤ 完成：开始执行（T05 dormant→ready、T13 ready→active）→ 完成条件满足收口
      store.transition_commitment!("cmt:e2e", "ready")
      store.transition_commitment!("cmt:e2e", "active")
      done = e2e_eval(store, "cmt:e2e", ::Time.utc(2026, 12, 19, 2, 0, 0), condition: "met")
      done.action.should eq(::Sebas::Orchestration::EvalAction::Close)
      store.commitment("cmt:e2e").state.should eq("completed")
      # 关闭未来唤醒：未决提醒取消、未投递替代
      store.pending_reminders_for("cmt:e2e").size.should eq(0)
      store.pending_delivery_for("cmt:e2e").should be_nil

      # ⑥ 关闭未来唤醒：终态不再唤醒、完成后再到点无提醒（迟到提醒为零）
      store.commitments_due("2027-01-01T00:00:00Z").map(&.id).should_not contain("cmt:e2e")
      late = e2e_eval(store, "cmt:e2e", ::Time.utc(2026, 12, 20, 1, 0, 1))
      late.action.should eq(::Sebas::Orchestration::EvalAction::Close)
      store.pending_delivery_for("cmt:e2e").should be_nil
      store.close
    end

    it "Today 视图渲染六段（创建后 Inbox 段进入，不占执行列表）" do
      store = e2e_store
      applier = ::Sebas::Orchestration::CommitmentCapture::Applier.new(store)
      result = CAP.parse("明年三月提醒我准备搬家。", E2E_NOW, E2E_TZ)
      result.status.should eq(E2E_CAP_OK)
      applier.capture(e2e_draft(result), "cmt:e2e-2", E2E_NOW)
      view = ::Sebas::Orchestration::TodayView.build(store.commitments_by_owner("user"), E2E_NOW)
      view.inbox.map(&.state).should eq(["dormant"]) # Inbox 段收 dormant/needs_clarification（#72 口径）
      view.current.should eq([] of ::Sebas::Platform::Store::CommitmentRow)
      store.close
    end
  end
end
