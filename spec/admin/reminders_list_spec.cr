require "spec"
require "file_utils"
require "json"
require "../../src/admin/commitment_admin"
require "../../src/platform/store/store"

# reminders.list spec（web 月历摊平的提醒来源）：全量清单 + ADMISSION_NOTICE
# 顶层标注（#77 条件②冻结口径）+ commitments.list 回执补露 due_wall/due_tz
# （due_at 与 due_wall 在 DB CHECK 下互斥，月历需要墙钟兜底才不漏墙钟承诺）。

def rem_spec_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-reminders-list-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rem_params(hash : Hash(String, JSON::Any)) : ::JSON::Any
  ::JSON::Any.new(hash)
end

def rem_s(value : String) : JSON::Any
  JSON::Any.new(value)
end

module Sebas
  describe "reminders.list（管理面提醒清单）" do
    it "全量回执：跨承诺、含三态，按 created_at 升序，带 channel_notices" do
      store = rem_spec_store
      admin = ::Sebas::Admin::CommitmentAdmin.new(store)
      now = Time.utc
      cid = "cmt-rem-1"
      store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
        id: cid, outcome: "交付周报", source: "spec", owner: "user", state: "active",
        due_at: "2026-12-20T09:00:00Z", prepare_window: nil, due_wall: nil, due_tz: nil,
        completion_condition: nil, followup_policy: nil, remind_policy: nil,
        plan_version: 1, paused: false, missing_fields: "[]", clarify_by: nil,
        next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
        created_at: now.to_rfc3339, updated_at: now.to_rfc3339
      ))
      [
        {id: "rem-2", due: "2026-12-20T08:30:00Z", state: "pending", at: now + 1.minutes},
        {id: "rem-1", due: "2026-12-20T09:00:00Z", state: "delivered", at: now},
        {id: "rem-3", due: nil, state: "cancelled", at: now + 2.minutes},
      ].each do |row_spec|
        store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
          id: row_spec[:id], commitment_id: cid, why: "到期前提醒 #{row_spec[:id]}",
          escalate_budget: 1, due_at: row_spec[:due], state: row_spec[:state],
          created_at: row_spec[:at].to_rfc3339
        ))
      end

      code, body = admin.handle("reminders.list", rem_params({} of String => JSON::Any))
      code.should eq(200)
      payload = JSON.parse(body)
      rows = payload["reminders"].as_a
      rows.size.should eq(3)
      rows.map(&.["id"].as_s).should eq(["rem-1", "rem-2", "rem-3"])
      rows.map(&.["state"].as_s).should eq(["delivered", "pending", "cancelled"])
      rows.first["commitment_id"].as_s.should eq(cid)
      rows.first["escalate_budget"].as_i.should eq(1)
      rows.first["why"].as_s.should contain("rem-1")
      payload["channel_notices"].as_a.size.should eq(1)
      store.close
    end

    it "commitments.list 回执显式补露 due_wall/due_tz：due_at 行两键 null、墙钟行成对出现" do
      store = rem_spec_store
      admin = ::Sebas::Admin::CommitmentAdmin.new(store)
      now = Time.utc
      store.insert_commitment(::Sebas::Platform::Store::CommitmentRow.new(
        id: "cmt-wall-1", outcome: "墙钟承诺", source: "spec", owner: "user", state: "active",
        due_at: nil, prepare_window: nil, due_wall: "2026-12-20 18:00", due_tz: "Asia/Shanghai",
        completion_condition: nil, followup_policy: nil, remind_policy: nil,
        plan_version: 1, paused: false, missing_fields: "[]", clarify_by: nil,
        next_wake_at: nil, wake_anchor_stale: false, ambiguous_local_time: false,
        created_at: now.to_rfc3339, updated_at: now.to_rfc3339
      ))

      code, body = admin.handle("commitments.list", rem_params({} of String => JSON::Any))
      code.should eq(200)
      row = JSON.parse(body)["commitments"].as_a.first
      row.as_h.has_key?("due_wall").should be_true
      row.as_h.has_key?("due_tz").should be_true
      row["due_at"].raw.should be_nil
      row["due_wall"].as_s.should eq("2026-12-20 18:00")
      row["due_tz"].as_s.should eq("Asia/Shanghai")
      store.close
    end
  end
end
