require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/today"
require "../../src/platform/store/store"

TD_NOW = ::Time.utc(2026, 12, 3, 18, 0, 0)

def td_commitment(id : String, state : String, due_at : String? = nil,
                  prepare_window : String? = nil) : ::Sebas::Platform::Store::CommitmentRow
  ::Sebas::Platform::Store::CommitmentRow.new(
    id: id, outcome: "o", source: "s", owner: "user", state: state,
    due_at: due_at, prepare_window: prepare_window, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
    next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: TD_NOW.to_rfc3339, updated_at: TD_NOW.to_rfc3339
  )
end

def td_tmp_store
  dir = Path[Dir.tempdir, "sebas-today-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  describe "today view & day-end operations (M5.2-WP4)" do
    today = ::Sebas::Orchestration::TodayView

    it "六段取数：当前/下一固定/今日任务/Projection/Inbox 分段正确（§3.4）" do
      rows = [
        td_commitment("cur", "active", due_at: TD_NOW.shift(days: 3).to_rfc3339),
        td_commitment("next", "ready", due_at: TD_NOW.shift(days: 1).to_rfc3339),
        td_commitment("task", "ready", due_at: TD_NOW.shift(hours: 2).to_rfc3339),
        td_commitment("sleep", "dormant"),
        td_commitment("gone", "completed"),
      ]
      view = today.build(rows, TD_NOW)
      view.current.map(&.id).should eq(["cur"])
      view.next_fixed.try(&.id).should eq("next") # due_at 最近非 active
      view.tasks.map(&.id).should eq(["task"])    # due_at 落今日
      view.projections.size.should eq(1)          # Projection 不落外部日历（纯计算）
      view.projections[0].planned_window.should contain("due_at=")
      view.projections[0].actual.should be_nil # 计划/实际分列（actual 首版 nil）
      view.work_sessions.should be_empty       # 与 Projection 分别查询（首版空集）
      view.inbox.map(&.id).should eq(["sleep"])
    end

    it "容量缺口：超容量任务计入风险段并附选项，不静默超载；容量足则无缺口" do
      rows = [
        td_commitment("t1", "ready", due_at: TD_NOW.shift(hours: 1).to_rfc3339),
        td_commitment("t2", "ready", due_at: TD_NOW.shift(hours: 2).to_rfc3339),
        td_commitment("t3", "ready", due_at: TD_NOW.shift(hours: 3).to_rfc3339),
      ]
      view = today.build(rows, TD_NOW, capacity: 2)
      gap = view.risks.find(&.starts_with?("容量缺口"))
      gap.should_not be_nil
      gap.to_s.should contain("t3")         # 超出项可指认（按 due_at 序）
      gap.to_s.should contain("reschedule") # 附四操作选项

      ok_view = today.build(rows, TD_NOW, capacity: 3)
      ok_view.risks.find(&.starts_with?("容量缺口")).should be_nil
    end

    it "风险段：逾期与 at_risk 显式列出（不堆积场，给选项）" do
      rows = [
        td_commitment("late", "overdue", due_at: TD_NOW.shift(days: -1).to_rfc3339),
        td_commitment("risk", "at_risk"),
      ]
      view = today.build(rows, TD_NOW, capacity: 5)
      view.risks.any?(&.starts_with?("逾期：late")).should be_true
      view.risks.any?(&.starts_with?("风险：risk")).should be_true
    end

    it "冻结口径标注常驻：提醒未并入 admission 在风险段可见，空数据也在（#77 条件②）" do
      empty = today.build(Array(::Sebas::Platform::Store::CommitmentRow).new, TD_NOW, capacity: 5)
      notice = Sebas::Orchestration::TodayView::ADMISSION_NOTICE
      empty.risks.should contain(notice)
      empty.risks.first.should eq(notice) # 常驻首位，不随数据变化
      notice.should contain("未并入统一 admission")
      notice.should contain("批次与字节预算")
    end

    it "日终四操作：各产生一次可指认状态迁移并留延期历史（验收）" do
      store = td_tmp_store
      now = TD_NOW.to_rfc3339
      store.insert_commitment(td_commitment("d1", "active", due_at: TD_NOW.shift(hours: 1).to_rfc3339))
      store.insert_commitment(td_commitment("d2", "ready", due_at: TD_NOW.shift(hours: 2).to_rfc3339))
      store.insert_commitment(td_commitment("d3", "ready", due_at: TD_NOW.shift(hours: 3).to_rfc3339))
      store.insert_commitment(td_commitment("d4", "waiting_condition")) # 矩阵内可直达 dormant

      store.day_end_operation!("d1", "complete", "completed", reason: "今日完成", operated_at: now)
      new_due = TD_NOW.shift(days: 1).to_rfc3339
      store.day_end_operation!("d2", "reschedule", "ready", new_planned_at: new_due, reason: "容量不足改期", operated_at: now)
      store.day_end_operation!("d3", "narrow", "ready", reason: "缩范围", operated_at: now)
      store.day_end_operation!("d4", "to_inbox", "dormant", reason: "退回 Inbox", operated_at: now)

      store.commitment("d1").state.should eq("completed")
      store.commitment("d2").due_at.should eq(new_due) # reschedule 实际改期
      store.commitment("d3").state.should eq("ready")  # narrow 自环保活
      store.commitment("d4").state.should eq("dormant")

      ["d1", "d2", "d3", "d4"].each do |id|
        history = store.commitment_history(id)
        history.size.should eq(1)             # 各留一条延期历史
        history[0].operated_at.should eq(now) # 可指认（操作时刻）
      end
      store.commitment_history("d2")[0].op.should eq("reschedule")
      store.commitment_history("d2")[0].old_planned_at.should_not be_nil
      store.commitment_history("d2")[0].new_planned_at.should eq(new_due)
      store.close
    end

    it "改期唯一路径与越权拒绝：overdue 无 reschedule 出边；非法 op 文法拒绝" do
      store = td_tmp_store
      store.insert_commitment(td_commitment("late", "overdue", due_at: TD_NOW.shift(days: -1).to_rfc3339))
      expect_raises(::Sebas::Platform::Store::StoreError, "T25 口径") do
        store.day_end_operation!("late", "reschedule", "overdue",
          new_planned_at: TD_NOW.shift(days: 1).to_rfc3339, reason: "逾期承诺不擅自延后硬期限（T25：改期须新开承诺）")
      end
      expect_raises(::Sebas::Platform::Store::StoreError, "四操作文法") do
        store.day_end_operation!("late", "snooze", "overdue") # 四操作之外无第二条改期路径
      end
      store.commitment_history("late").should be_empty # 越权操作不留历史
      store.close
    end

    it "整改①：to_inbox 后今日任务候选排除 Inbox 态（退回即出容量与 Projection）" do
      store = td_tmp_store
      due = TD_NOW.shift(hours: 1).to_rfc3339
      store.insert_commitment(td_commitment("ib1", "waiting_condition", due_at: due))
      store.day_end_operation!("ib1", "to_inbox", "dormant", reason: "退回 Inbox")
      row = store.commitment("ib1")
      row.state.should eq("dormant")
      row.due_at.should_not be_nil # due_at 保留（历史可查）

      view = ::Sebas::Orchestration::TodayView.build([row], TD_NOW, capacity: 5)
      view.tasks.map(&.id).should be_empty    # 不再占今日任务段
      view.projections.should be_empty        # 不再出 Projection
      view.inbox.map(&.id).should eq(["ib1"]) # 落 Inbox 段
      store.close
    end

    it "整改②：to_inbox 状态边 T29——ready/active/at_risk 均可退回 dormant" do
      store = td_tmp_store
      {"r1" => "ready", "a1" => "active", "k1" => "at_risk"}.each do |id, state|
        store.insert_commitment(td_commitment(id, state))
        store.day_end_operation!(id, "to_inbox", "dormant", reason: "退回 Inbox")
        store.commitment(id).state.should eq("dormant")
      end
      store.close
    end

    it "整改③：操作↔目标态配对校验——complete 落 active 的假收口被拒" do
      store = td_tmp_store
      store.insert_commitment(td_commitment("pair1", "active"))
      expect_raises(::Sebas::Platform::Store::StoreError, "目标态不配对") do
        store.day_end_operation!("pair1", "complete", "active") # complete 须落 completed
      end
      expect_raises(::Sebas::Platform::Store::StoreError, "目标态不配对") do
        store.day_end_operation!("pair1", "to_inbox", "active") # to_inbox 须落 dormant
      end
      expect_raises(::Sebas::Platform::Store::StoreError, "目标态不配对") do
        store.day_end_operation!("pair1", "narrow", "completed") # narrow 须自环保活
      end
      store.commitment("pair1").state.should eq("active") # 未被假操作污染
      store.commitment_history("pair1").should be_empty
      store.close
    end

    it "整改④：墙钟截止承诺 reschedule 冻结拒绝（due_wall 与 due_at 互斥 CHECK）" do
      store = td_tmp_store
      row = td_commitment("wall1", "ready", due_at: TD_NOW.shift(days: 1).to_rfc3339)
      wall_row = ::Sebas::Platform::Store::CommitmentRow.new(
        id: row.id, outcome: row.outcome, source: row.source, owner: row.owner, state: row.state,
        due_at: nil, prepare_window: nil, due_wall: "2026-12-05T09:00:00", due_tz: "Asia/Shanghai",
        completion_condition: nil, followup_policy: nil, remind_policy: nil,
        plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
        next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
        created_at: TD_NOW.to_rfc3339, updated_at: TD_NOW.to_rfc3339
      )
      store.insert_commitment(wall_row)
      expect_raises(::Sebas::Platform::Store::StoreError, "墙钟截止") do
        store.day_end_operation!("wall1", "reschedule", "ready",
          new_planned_at: TD_NOW.shift(days: 2).to_rfc3339, reason: "墙钟承诺改期冻结")
      end
      store.close
    end
  end
end
