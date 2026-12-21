require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 受控重计划 spec（M10-WP6 #834，unattended-recovery.md §12 + §7 共享
# deadline）。复用 recovery_writer_spec 的 RwTimeBox/rw_* 助手（合跑时同
# 编译单元）。

def rp_actions_meta : Array(::Sebas::Orchestration::Replan::ReplanWorkflowAction)
  [
    ::Sebas::Orchestration::Replan::ReplanWorkflowAction.new("probe", "safe"),
    ::Sebas::Orchestration::Replan::ReplanWorkflowAction.new("send", "effectful"),
    ::Sebas::Orchestration::Replan::ReplanWorkflowAction.new("unknown", "effectful"),
  ]
end

R = ::Sebas::Orchestration::Replan

module Sebas
  describe "replan (M10-WP6 #834)" do
    it "parse：合法建议解析；禁改键（approval/白名单/幂等键）整体 invalid" do
      ok = R.parse(%({"explanation": "timeout on send", "actions": [{"tool": "probe", "args": {}, "replay": "safe"}]}))
      ok = ok.should_not be_nil
      ok.actions.size.should eq(1)
      ok.actions[0].tool.should eq("probe")

      R.parse(%({"explanation": "x", "approval": {"mode": "off"}})).should be_nil
      R.parse(%({"explanation": "x", "actions": [{"tool": "send", "idempotency_key": "evil"}]})).should be_nil
      R.parse(%({"explanation": "x", "actions": [{"tool": "send", "tools_allow": ["all"]}]})).should be_nil
      R.parse("not json").should be_nil
      R.parse(%({"actions": []})).should be_nil # 缺 explanation
    end

    it "闸：模型建议重试 outcome_unknown 副作用被确定性拒绝（§12）" do
      s = R.parse(<<-JSON
        {"explanation": "maybe transient", "retry_target": "unknown",
          "actions": [{"tool": "probe", "args": {}, "replay": "safe"}]}
        JSON
      ).should_not be_nil
      gate = R.gate(s, rp_actions_meta, "unknown")
      gate.verdict.rejected?.should be_true
      gate.reason.should contain("outcome_unknown")
    end

    it "闸：既有 safe 动作 AutoOk；新增动作需确认；改变 effectful 语义需确认" do
      ok = R.parse(%({"explanation": "retry probe", "actions": [{"tool": "probe", "args": {}, "replay": "safe"}]})).should_not be_nil
      R.gate(ok, rp_actions_meta, nil).verdict.auto_ok?.should be_true

      add_effectful = R.parse(%({"explanation": "add webhook", "actions": [{"tool": "newhook", "args": {}, "replay": "effectful"}]})).should_not be_nil
      g2 = R.gate(add_effectful, rp_actions_meta, nil)
      g2.verdict.needs_confirmation?.should be_true
      g2.reason.should contain("新增动作")

      flip = R.parse(%({"explanation": "escalate", "actions": [{"tool": "probe", "args": {}, "replay": "effectful"}]})).should_not be_nil
      g3 = R.gate(flip, rp_actions_meta, nil)
      g3.verdict.needs_confirmation?.should be_true
      g3.reason.should contain("改变 effectful 语义")
    end

    it "脚本化 provider 端到端：失败 → 建议经闸入账本；provider 失败不卡 worker" do
      dir = Path[Dir.tempdir, "sebas-rp-spec", Random::Secure.hex(4)]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      db = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      ledger = ::Sebas::Orchestration::Ledger.new(db)
      box = RwTimeBox.new(::Time.utc(2026, 12, 20, 12, 0, 0))
      engine = ::Sebas::Orchestration::Engine.new(db,
        ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new))
      payload = ::Sebas::Platform::Store::RunRecoveryPayload.new(
        "run:wf-rp:evt-1", "send", "message.send", "effectful", true, "phase:1",
        "send_timeout", "outcome_unknown", 1, nil, box.now.to_rfc3339)
      workflow = ::Sebas::Orchestration::DSL::Workflow.new("wf-rp", "t", true,
        ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/wf-rp"),
        [
          ::Sebas::Orchestration::DSL::Action.new("probe", "memory.search", "{}", "safe", "", "", 300),
          ::Sebas::Orchestration::DSL::Action.new("send", "message.send", "{}", "effectful", "k:${trigger.event_id}", "", 300),
        ], nil, nil, nil)

      # provider 正常：生成建议经闸入账本（auto_ok）
      good = rp_scripted_provider([%({"explanation": "send timed out; suggest safe probe only", "actions": [{"tool": "probe", "args": {}, "replay": "safe"}]})])
      d2 = ::Sebas::Orchestration::RecoveryDispatcher.new(db, engine,
        ledger, clock: -> { box.now }, jitter: -> { 0.0 }, registry: nil, replan_provider: good)
      d2.generate_replan_suggestion(workflow, "run:wf-rp:evt-1",
        workflow.actions[1], payload)
      kinds = ledger.replay("run:wf-rp:evt-1").map(&.kind)
      kinds.should contain("recovery.replan")
      entry = ledger.replay("run:wf-rp:evt-1").find(&.kind.==("recovery.replan")).should_not be_nil
      body = ::JSON.parse(entry.payload)
      body["gate"].as_s.should eq("autook")

      # provider 抛异常：不卡 worker（方法 rescue），账本无第二条
      bad = ::Sebas::Providers::FakeProvider.new("fake/replan")
      bad.failure_every = 1
      d3 = ::Sebas::Orchestration::RecoveryDispatcher.new(db, engine,
        ledger, clock: -> { box.now }, jitter: -> { 0.0 }, registry: nil, replan_provider: bad)
      d3.generate_replan_suggestion(workflow, "run:wf-rp:evt-1",
        workflow.actions[1], payload)
      ledger.replay("run:wf-rp:evt-1").count(&.kind.==("recovery.replan")).should eq(1)
      db.close
    end
  end
end

def rp_scripted_provider(script : Array(String)) : ::Sebas::Providers::FakeProvider
  ::Sebas::Providers::FakeProvider.new("fake/replan", script)
end
