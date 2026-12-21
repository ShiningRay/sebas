require "spec"
require "file_utils"
require "json"
require "../../src/platform/store/store"
require "../../src/orchestration/recoveries_view"

# recoveries 只读投影 spec（M10-WP2 #830）：字段白名单、谱系次数、脱敏闭集、
# 状态过滤。脱敏断言以「投影键闭集 ⊆ 白名单」+「敏感值不出现」双口径收口。
module RecoveriesViewSpec
  def self.tmp_store(name : String) : ::Sebas::Platform::Store::Store
    dir = Path[Dir.tempdir, "sebas-recoveries-view-spec", name]
    FileUtils.rm_rf(dir)
    ::Sebas::Platform::Store::Store.new(dir / "store.db", dir / "sessions")
  end

  def self.payload(run_id = "run:wf1:evt1", action_id = "a1") : ::Sebas::Platform::Store::RunRecoveryPayload
    ::Sebas::Platform::Store::RunRecoveryPayload.new(
      original_run_id: run_id, action_id: action_id, tool: "rr.effect",
      replay: "safe", idempotent: true, checkpoint: "phase:2",
      error_code: "tool_timeout", error_category: "transient",
      attempts: 1, deadline_at: "2026-12-19T14:00:00Z",
      failed_at: "2026-12-19T12:00:00Z")
  end

  # 投影字段白名单（与 recoveries_view.cr recovery_json 同步维护；
  # 出现白名单外键 = 泄露面扩大，必须同时修两处并说明理由）。
  WHITELIST = %w[
    id original_run_id action_id tool status error_code error_category replay
    idempotent checkpoint attempts last_attempt_id last_attempt_status
    next_wake_at deadline_at failed_at created_at claimed_by claim_expires_at
    next_action attempts_detail
  ]
end

describe "recoveries 只读投影（M10-WP2）" do
  it "list：投影字段齐备，attempt 次数按 tasks 谱系现算" do
    store = RecoveriesViewSpec.tmp_store("list")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    store.create_task("run:wf1:evt1", "run", payload: %({"password": "hunter2"}))
    store.fail_task("run:wf1:evt1", %({"password": "hunter2"}))
    store.create_task("run:wf1:evt1:replay:1", "run")
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    list = view.list
    list.size.should eq(1)
    entry = list[0].as_h
    entry["attempts"].as_i.should eq(2)
    entry["last_attempt_id"].as_s.should eq("run:wf1:evt1:replay:1")
    entry["status"].as_s.should eq("retry_wait")
    entry["error_code"].as_s.should eq("tool_timeout")
    entry["checkpoint"].as_s.should eq("phase:2")
    entry["next_wake_at"].as_s.should eq("2026-12-19T12:00:30Z")
    entry["deadline_at"].as_s.should eq("2026-12-19T14:00:00Z")
    store.close
  end

  it "脱敏闭集：投影键 ⊆ 白名单；run 行参数正文（含 password）不外泄" do
    store = RecoveriesViewSpec.tmp_store("redaction")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
    # run 行 payload 携带敏感形态字段（模拟真实参数正文落库）——投影不得透出
    store.create_task("run:wf1:evt1", "run",
      payload: %({"password": "hunter2", "api_key": "sk-123", "args": {"query": "s"}}))
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    got_entry = view.get(id).should_not be_nil
    [view.list, [JSON::Any.new(got_entry)]].each do |views|
      views.each do |entry|
        keys = entry.as_h.keys
        keys.each do |key|
          RecoveriesViewSpec::WHITELIST.should contain(key)
        end
        entry.as_h.keys.should_not contain("args")
        text = entry.to_json
        text.should_not contain("hunter2")
        text.should_not contain("sk-123")
        text.should_not contain("password")
        text.should_not contain("api_key")
      end
    end
    store.close
  end

  it "state 过滤：active 不含用户终态（skipped）；all 全量审计视角" do
    store = RecoveriesViewSpec.tmp_store("filter")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    store.create_run_recovery(RecoveriesViewSpec.payload(run_id: "run:wf1:evt2"),
      "2026-12-19T12:00:30Z")
    id1, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
    store.transition_run_recovery(id1, "retry_wait", "skipped").should be_true
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    view.list("active").size.should eq(1)
    view.list("active")[0].as_h["original_run_id"].as_s.should eq("run:wf1:evt2")
    view.list("all").size.should eq(2)
    expect_raises(ArgumentError) { view.list("bogus") }
    store.close
  end

  it "get：单条 + attempts_detail 谱系明细；不存在回 nil" do
    store = RecoveriesViewSpec.tmp_store("get")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
    store.create_task("run:wf1:evt1", "run")
    store.create_task("run:wf1:evt1:replay:1", "run")
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    got = view.get(id).should_not be_nil
    got["attempts_detail"].as_a.size.should eq(2)
    got["attempts_detail"].as_a[0]["run_id"].as_s.should eq("run:wf1:evt1")
    view.get("rec-does-not-exist").should be_nil
    store.close
  end

  it "未认领行 claimed_by/claim_expires_at 为 null（不臆造租约）" do
    store = RecoveriesViewSpec.tmp_store("lease-null")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    entry = view.get(id).should_not be_nil
    entry["claimed_by"].raw.should be_nil
    entry["claim_expires_at"].raw.should be_nil
    store.close
  end

  it "next_action 按状态派生（M10-WP4 #832，§10 下一动作）" do
    store = RecoveriesViewSpec.tmp_store("next-action")
    store.create_run_recovery(RecoveriesViewSpec.payload, "2026-12-19T12:00:30Z")
    view = ::Sebas::Orchestration::RecoveriesView.new(store)
    view.list("active")[0].as_h["next_action"].as_s.should eq("skip/cancel") # retry_wait

    id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
    store.transition_run_recovery(id, "retry_wait", "skipped")
    store.create_run_recovery(RecoveriesViewSpec.payload(run_id: "run:wf1:evt2"),
      "2026-12-19T12:00:30Z")
    id2, _ = store.run_recovery_identity("run:wf1:evt2", "a1")
    store.transition_run_recovery(id2, "retry_wait", "needs_attention")
    view.list("active")[0].as_h["next_action"].as_s.should eq("resume/retry/skip/cancel")
    store.close
  end
end
