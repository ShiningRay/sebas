require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 恢复通知器 spec（M10-WP4 #832，§10）：同因去重（目标+原因）、状态变化才
# 更新、Delivery 失败不污染目标与 Run、engine 会话无出站目标仅账本留痕。

def rn_tmp_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-rn-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  describe "recovery notifier (M10-WP4 #832)" do
    it "同因去重：同一目标同一原因只发一条；原因变化才更新（§10）" do
      store = rn_tmp_store
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      sent = [] of String
      notifier = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger,
        deliver: ->(notice : ::Sebas::Orchestration::RecoveryNotifier::Notice) do
          sent << "#{notice.original_run_id}:#{notice.reason}"
          ::Sebas::Channels::SendResult.success("m-#{sent.size}")
        end)

      notifier.notify("run:x:evt-1", "rec-1", "waiting_user", "need creds",
        "agent:main:acc-a:email:a@x", ::Time.utc).should be_true
      # 同因 → 去重跳过
      notifier.notify("run:x:evt-1", "rec-1", "waiting_user", "need creds again",
        "agent:main:acc-a:email:a@x", ::Time.utc).should be_false
      # 原因变化 → 更新
      notifier.notify("run:x:evt-1", "rec-1", "budget_exhausted", "budget out",
        "agent:main:acc-a:email:a@x", ::Time.utc).should be_true
      # 其它目标不受去重影响
      notifier.notify("run:y:evt-2", "rec-2", "waiting_user", "need creds",
        nil, ::Time.utc).should be_true

      sent.size.should eq(2)
      kinds = ledger.replay("run:x:evt-1").select(&.kind.==("recovery.notify"))
      kinds.size.should eq(2) # 只两条账本（第三条被去重）
      store.close
    end

    it "Delivery 失败/抛异常只影响通知本身，不改变恢复记录与 Run（§10）" do
      store = rn_tmp_store
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      store.create_task("run:z:evt-1", "run", payload: %({"workflow": "wf"}))
      store.fail_task("run:z:evt-1", "boom")
      rid, _ = store.run_recovery_identity("run:z:evt-1", "probe")
      payload = ::Sebas::Platform::Store::RunRecoveryPayload.new(
        "run:z:evt-1", "probe", "tool", "safe", true, nil, "code_x", "transient", 1,
        nil, ::Time.utc.to_rfc3339)
      store.create_run_recovery(payload, ::Time.utc.to_rfc3339)
      row_before = store.run_recovery(rid).should_not be_nil

      # 渠道返回失败
      failing = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger,
        deliver: ->(_n : ::Sebas::Orchestration::RecoveryNotifier::Notice) { ::Sebas::Channels::SendResult.error("smtp down") })
      failing.notify("run:z:evt-1", rid, "budget_exhausted", "out of budget",
        "agent:main:acc-a:email:a@x", ::Time.utc).should be_true
      # 渠道抛异常
      raising = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger,
        deliver: ->(_n : ::Sebas::Orchestration::RecoveryNotifier::Notice) { raise "channel explode" })
      raising.notify("run:z:evt-1", rid, "deadline_risk", "deadline near",
        "agent:main:acc-a:email:a@x", ::Time.utc).should be_true

      # 恢复记录与 Run 状态原样（Delivery 不污染）
      row_after = store.run_recovery(rid).should_not be_nil
      row_after.state.should eq(row_before.state)
      store.task_status?("run:z:evt-1").should eq("failed")
      store.close
    end

    it "engine/orchestration 内部会话无出站目标：仅账本留痕，不调用投递（§10）" do
      store = rn_tmp_store
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      calls = 0
      notifier = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger,
        deliver: ->(_n : ::Sebas::Orchestration::RecoveryNotifier::Notice) do
          calls += 1
          ::Sebas::Channels::SendResult.success
        end)
      notifier.notify("run:z:evt-2", "rec-3", "deadline_risk", "deadline approaching",
        "agent:main:engine:orchestration", ::Time.utc).should be_true
      calls.should eq(0) # 无外部收件人 → 不投递
      ledger.replay("run:z:evt-2").map(&.kind).should contain("recovery.notify")
      store.close
    end
  end
end
