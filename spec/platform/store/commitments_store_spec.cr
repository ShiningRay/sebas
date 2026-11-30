require "spec"
require "file_utils"
require "../../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def commitment_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-commitments-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def commitment_row(id : String, state : String = "ready", owner : String = "user-a",
                   next_wake_at : String? = nil, **overrides) : ::Sebas::Platform::Store::CommitmentRow
  defaults = {
    id: id, outcome: "交付周报", source: "用户原话", owner: owner, state: state,
    due_at: nil, prepare_window: nil, due_wall: nil, due_tz: nil,
    completion_condition: nil, followup_policy: nil, remind_policy: nil,
    plan_version: 1, paused: false, missing_fields: nil, clarify_by: nil,
    next_wake_at: next_wake_at, wake_anchor_stale: false, ambiguous_local_time: false,
    created_at: "2026-11-30T00:00:00Z", updated_at: "2026-11-30T00:00:00Z",
  }
  merged = defaults.merge(overrides)
  ::Sebas::Platform::Store::CommitmentRow.new(**merged)
end

def delivery_row(id : String, commitment_id : String, state : String = "scheduled",
                 supersedes : String? = nil) : ::Sebas::Platform::Store::DeliveryRow
  ::Sebas::Platform::Store::DeliveryRow.new(
    id: id, reminder_id: "rem-1", commitment_id: commitment_id, trigger_reason: "deadline_reminder",
    plan_version: 1, channel: "email", state: state, supersedes: supersedes,
    sent_at: nil, created_at: "2026-11-30T00:00:00Z"
  )
end

module Sebas
  module Platform
    module Store
      describe "Sebas::Platform::Store::CommitmentStoreMethods" do
        it "persists and reads back a commitment (create/get/update)" do
          store = commitment_store("crud")
          store.insert_commitment(commitment_row("c-1", "dormant", next_wake_at: "2026-12-01T09:00:00Z"))
          row = store.commitment("c-1")
          row.state.should eq("dormant")
          row.owner.should eq("user-a")
          row.next_wake_at.should eq("2026-12-01T09:00:00Z")
          row.plan_version.should eq(1)
          row.paused.should be_false
          store.commitment?("missing").should be_nil
          # 字段更新：改字段不动 state（state 只经 transition_commitment!）
          store.update_commitment(commitment_row("c-1", "dormant",
            next_wake_at: "2026-12-02T09:00:00Z", paused: true))
          updated = store.commitment("c-1")
          updated.paused.should be_true
          updated.next_wake_at.should eq("2026-12-02T09:00:00Z")
          updated.state.should eq("dormant")
          store.close
        end

        it "rejects needs_clarification rows without missing_fields or clarify_by (验收③ DB 级 CHECK)" do
          store = commitment_store("clarify-check")
          # 缺失字段为空数组：CHECK 拒绝
          expect_raises(::SQLite3::Exception) do
            store.insert_commitment(commitment_row("c-bad1", "needs_clarification",
              missing_fields: "[]", clarify_by: "2026-12-05T00:00:00Z"))
          end
          # clarify_by 缺失：CHECK 拒绝
          expect_raises(::SQLite3::Exception) do
            store.insert_commitment(commitment_row("c-bad2", "needs_clarification",
              missing_fields: %(["due_time"]), clarify_by: nil))
          end
          # 合法行：missing_fields 非空且 clarify_by 齐备
          store.insert_commitment(commitment_row("c-ok", "needs_clarification",
            missing_fields: %(["due_time"]), clarify_by: "2026-12-05T00:00:00Z"))
          store.commitment("c-ok").state.should eq("needs_clarification")
          store.close
        end

        it "enforces due_wall/due_tz pairing and due_at mutual exclusion (CHECK 约束)" do
          store = commitment_store("wall-check")
          # due_wall 无 due_tz：拒绝
          expect_raises(::SQLite3::Exception) do
            store.insert_commitment(commitment_row("c-w1", due_wall: "2026-12-01T09:00:00", due_tz: nil))
          end
          # due_wall 与 due_at 并存：拒绝
          expect_raises(::SQLite3::Exception) do
            store.insert_commitment(commitment_row("c-w2",
              due_wall: "2026-12-01T09:00:00", due_tz: "America/New_York", due_at: "2026-12-01T14:00:00Z"))
          end
          store.close
        end

        it "allows only matrix transitions through the single transition! entry (验收②)" do
          store = commitment_store("transition")
          store.insert_commitment(commitment_row("c-t1", "ready"))
          # 合法链：ready → active → completed（T13 → T17）
          store.transition_commitment!("c-t1", "active")
          store.transition_commitment!("c-t1", "completed")
          store.commitment("c-t1").state.should eq("completed")
          # 越权：completed 是终态，completed → active 不在矩阵（验收②）
          expect_raises(StoreError, "状态迁移越权") do
            store.transition_commitment!("c-t1", "active")
          end
          # 越权：needs_clarification 不在「任意活跃态自环」集合（T26 只覆盖活跃态）
          store.insert_commitment(commitment_row("c-t2", "needs_clarification",
            missing_fields: %(["due_time"]), clarify_by: "2026-12-05T00:00:00Z"))
          expect_raises(StoreError, "状态迁移越权") do
            store.transition_commitment!("c-t2", "needs_clarification")
          end
          # 合法：needs_clarification → ready（T07 补全重判）
          store.transition_commitment!("c-t2", "ready").state.should eq("ready")
          # T26 静默续眠：活跃态自环合法（Checkpoint 无新信息原样续眠）
          store.transition_commitment!("c-t2", "ready").state.should eq("ready")
          store.close
        end

        it "lists commitments by owner and optional state (按 owner 列举)" do
          store = commitment_store("owner")
          # created_at 各不相同：排序断言才有确定序（同刻并发插入的次序 SQLite 不承诺）
          store.insert_commitment(commitment_row("c-o1", "ready", owner: "user-a",
            created_at: "2026-11-30T00:00:01Z"))
          store.insert_commitment(commitment_row("c-o2", "dormant", owner: "user-a",
            created_at: "2026-11-30T00:00:02Z"))
          store.insert_commitment(commitment_row("c-o3", "ready", owner: "user-b"))
          store.commitments_by_owner("user-a").map(&.id).should eq(["c-o1", "c-o2"])
          store.commitments_by_owner("user-a", "ready").map(&.id).should eq(["c-o1"])
          store.commitments_by_owner("nobody").should be_empty
          store.close
        end

        it "queries the wake window and filters stale/paused/terminal rows (按时间窗)" do
          store = commitment_store("window")
          store.insert_commitment(commitment_row("c-w1", "dormant", next_wake_at: "2026-12-01T08:00:00Z"))
          store.insert_commitment(commitment_row("c-w2", "waiting_condition", next_wake_at: "2026-12-01T09:00:00Z"))
          # 待重算锚：不参与唤醒排序（§3 缓存锚口径）
          stale = commitment_row("c-stale", "dormant", next_wake_at: "2026-12-01T07:00:00Z",
            wake_anchor_stale: true)
          store.insert_commitment(stale)
          # 暂停行：不参与
          paused = commitment_row("c-paused", "dormant", next_wake_at: "2026-12-01T07:30:00Z", paused: true)
          store.insert_commitment(paused)
          # 终态行：不参与
          store.insert_commitment(commitment_row("c-done", "completed", next_wake_at: "2026-12-01T06:00:00Z"))
          # 无 next_wake_at：不参与
          store.insert_commitment(commitment_row("c-nowake", "ready"))
          due = store.commitments_due("2026-12-01T10:00:00Z")
          due.map(&.id).should eq(["c-w1", "c-w2"])
          # 窗口之外不返回
          store.commitments_due("2026-12-01T08:30:00Z").map(&.id).should eq(["c-w1"])
          store.close
        end

        it "persists checkpoints and reminders" do
          store = commitment_store("checkpoints")
          store.insert_commitment(commitment_row("c-cp", "active"))
          store.insert_checkpoint(::Sebas::Platform::Store::CheckpointRow.new(
            id: "cp-1", commitment_id: "c-cp", reason: "time_due", condition: nil,
            context_version: 1, result: "notified", next_action: "none",
            evaluated_at: "2026-12-01T09:00:00Z"))
          store.insert_checkpoint(::Sebas::Platform::Store::CheckpointRow.new(
            id: "cp-2", commitment_id: "c-cp", reason: "condition_check", condition: %({"expr": "x"}),
            context_version: 2, result: "condition_met", next_action: nil,
            evaluated_at: "2026-12-02T09:00:00Z"))
          store.checkpoints_for("c-cp").map(&.id).should eq(["cp-1", "cp-2"])
          # reminders
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-1", commitment_id: "c-cp", why: "deadline", escalate_budget: 2,
            due_at: "2026-12-01T08:00:00Z", state: "pending", created_at: "2026-12-01T00:00:00Z"))
          # nil 时 try 产出 nil → eq(2) 失败，等同断言存在
          store.reminder?("rem-1").try(&.escalate_budget).should eq(2)
          store.close
        end

        it "rejects a second pending delivery at the DB level (验收① 不变式 1)" do
          store = commitment_store("invariant1")
          store.insert_commitment(commitment_row("c-inv", "active"))
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-1", commitment_id: "c-inv", why: "deadline", escalate_budget: 0,
            due_at: nil, state: "pending", created_at: "2026-12-01T00:00:00Z"))
          # 第一条 scheduled 正常
          store.insert_delivery(delivery_row("d-1", "c-inv", "scheduled"))
          # 第二条 scheduled：直撞部分唯一索引 uq_deliveries_scheduled（验收①）
          expect_raises(::SQLite3::Exception) do
            store.insert_delivery(delivery_row("d-2", "c-inv", "scheduled"))
          end
          # supersedes 豁免：新行替代旧 scheduled 后正常
          store.supersede_delivery!("d-1", delivery_row("d-3", "c-inv", "scheduled"))
          store.delivery("d-1").state.should eq("superseded")
          store.delivery("d-3").supersedes.should eq("d-1")
          # 已有替代者的行转 sent：M5.2-WP3 起七态迁移表前置拦截（superseded
          # 无出边）；触发器 2a 仍在 DB 级兜底（防御绕过应用层的直写）
          expect_raises(::Sebas::Platform::Store::StoreError, "七态迁移表") do
            store.transition_delivery!("d-1", "superseded", "sent")
          end
          # 新行发送：scheduled → sent 携 sent_at
          store.transition_delivery!("d-3", "scheduled", "sent", sent_at: "2026-12-01T09:00:00Z")
          store.delivery("d-3").sent_at.should eq("2026-12-01T09:00:00Z")
          # sent 后插入第二条未决：无替代者 → 触发器拒绝
          expect_raises(::SQLite3::Exception) do
            store.insert_delivery(delivery_row("d-4", "c-inv", "scheduled"))
          end
          store.close
        end

        it "guards delivery transitions with from-state checks" do
          store = commitment_store("delivery-guard")
          store.insert_commitment(commitment_row("c-dg", "active"))
          store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
            id: "rem-1", commitment_id: "c-dg", why: "deadline", escalate_budget: 0,
            due_at: nil, state: "pending", created_at: "2026-12-01T00:00:00Z"))
          store.insert_delivery(delivery_row("d-g1", "c-dg", "scheduled"))
          expect_raises(StoreError, "期望 from=sent") do
            store.transition_delivery!("d-g1", "sent", "seen")
          end
          # 仅未决态可被替代
          store.transition_delivery!("d-g1", "scheduled", "expired")
          expect_raises(StoreError, "仅未决态") do
            store.supersede_delivery!("d-g1", delivery_row("d-g2", "c-dg", "scheduled"))
          end
          store.close
        end
      end
    end

    it "clarify_complete! 原子迁移+清缺：from 守卫与矩阵越权拒绝（#73）" do
      store = commitment_store("clarify-complete")
      row = commitment_row("cs-cl1", "needs_clarification",
        missing_fields: ["followup_basis"].to_json, clarify_by: "2026-12-07T12:00:00Z")
      store.insert_commitment(row)
      done = commitment_row("cs-cl1", "dormant",
        missing_fields: nil, clarify_by: nil, next_wake_at: "2026-12-15T09:00:00Z",
        updated_at: "2026-11-30T01:00:00Z")
      updated = store.clarify_complete!("needs_clarification", done)
      updated.state.should eq("dormant")
      updated.missing_fields.should be_nil
      updated.clarify_by.should be_nil
      updated.next_wake_at.should eq("2026-12-15T09:00:00Z")
      # from 不符 → 拒（guarded UPDATE：行已迁移）
      expect_raises(::Sebas::Platform::Store::StoreError, "已被他处迁移") do
        store.clarify_complete!("needs_clarification", done)
      end
      # 矩阵越权 → 拒（needs_clarification → active 无此边）
      bad = commitment_row("cs-cl2", "needs_clarification",
        missing_fields: ["followup_basis"].to_json, clarify_by: "2026-12-07T12:00:00Z")
      store.insert_commitment(bad)
      bad_done = commitment_row("cs-cl2", "active",
        missing_fields: nil, clarify_by: nil, updated_at: "2026-11-30T01:00:00Z")
      expect_raises(::Sebas::Platform::Store::StoreError, "不在转移矩阵") do
        store.clarify_complete!("needs_clarification", bad_done)
      end
      store.close
    end

    it "转移矩阵补 dormant → waiting_condition 边（T07/T08 暂缓路径，#374 review ③）" do
      store = commitment_store("t07-edge")
      row = commitment_row("cs-t07", "dormant")
      store.insert_commitment(row)
      updated = store.transition_commitment!("cs-t07", "waiting_condition")
      updated.state.should eq("waiting_condition")
      store.close
    end
  end
end
