require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/engine"
require "../../src/orchestration/run_recovery"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 副作用计数工具（M5.1-WP4 spec 观测口径）：effectful——动作级 replay 未标注
# 即不自动重跑；count 即「副作用投递次数」。
class RecoverySideEffectTool < ::Sebas::Tools::Tool
  @list = [] of String
  @mutex = Mutex.new

  def initialize
    super("rr.effect", "side effect counter", ::Sebas::Tools::ReplaySemantics::Effectful, ::Sebas::Tools::Risk::Medium)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @mutex.synchronize { @list << args["label"]?.try(&.as_s?).to_s }
    ::Sebas::Tools::ToolResult.success("applied")
  end

  def count : Int32
    @mutex.synchronize { @list.size }
  end
end

def rr_tmp_store
  dir = Path[Dir.tempdir, "sebas-run-recovery-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rr_engine(store, tool : RecoverySideEffectTool, ledger = nil) : ::Sebas::Orchestration::Engine
  registry = ::Sebas::Tools::Registry.new
  registry.register(tool)
  ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new), "engine", ledger)
end

def rr_workflow(id : String, actions : Array({id: String, replay: String})) : ::Sebas::Orchestration::DSL::Workflow
  parsed = actions.map do |a|
    ::Sebas::Orchestration::DSL::Action.new(a[:id], "rr.effect", %({"label": "#{id}-#{a[:id]}"}), a[:replay], "", "", 300)
  end
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"), parsed, nil)
end

module Sebas
  describe "run recovery (M5.1-WP4)" do
    describe "classify_action（memo 恢复态分类）" do
      it "nil/空 = 未开始；done:/failed: = 终态；running 与未知值 = 中断（从严）" do
        rr = ::Sebas::Orchestration::RunRecovery
        rr.classify_action(nil).should eq(::Sebas::Orchestration::ActionRecovery::Unattempted)
        rr.classify_action("").should eq(::Sebas::Orchestration::ActionRecovery::Unattempted)
        rr.classify_action("done:counted").should eq(::Sebas::Orchestration::ActionRecovery::Completed)
        rr.classify_action("failed:boom").should eq(::Sebas::Orchestration::ActionRecovery::Failed)
        rr.classify_action("running").should eq(::Sebas::Orchestration::ActionRecovery::Interrupted)
        rr.classify_action("whatever").should eq(::Sebas::Orchestration::ActionRecovery::Interrupted)
      end
    end

    describe "replayable?（§7.3 工具级二分）" do
      it "仅显式 safe 可自动重跑；未标注/effectful 一律不可" do
        rr = ::Sebas::Orchestration::RunRecovery
        rr.replayable?("safe").should be_true
        rr.replayable?("effectful").should be_false
        rr.replayable?("").should be_false
      end
    end

    describe "review_run（恢复裁决）" do
      it "effectful 中断 → 禁续跑；safe 中断 → 可续跑；未开始/已完成不阻断" do
        rr = ::Sebas::Orchestration::RunRecovery
        wf = rr_workflow("wf-review", [{id: "a0", replay: ""}, {id: "a1", replay: "safe"}, {id: "a2", replay: ""}])
        run_id = "run:wf-review:evt-r"
        memos = {"action:#{run_id}:a0" => "done:applied", "action:#{run_id}:a1" => "running"}
        lookup = ->(key : String) { memos[key]? }

        review = rr.review_run(run_id, wf.actions, lookup)
        review.unknown_effects.should eq([] of String)
        review.interrupted_safe.should eq(["a1"])
        review.resumable?.should be_true

        # effectful 断言须用 replay 未标注的独立 workflow（wf-review 的 a1 是 safe）
        wf_effectful = rr_workflow("wf-review-e", [{id: "a1", replay: ""}])
        memos_effectful = {"action:#{run_id}:a1" => "running"}
        lookup_effectful = ->(key : String) { memos_effectful[key]? }
        review2 = rr.review_run(run_id, wf_effectful.actions, lookup_effectful)
        review2.unknown_effects.should eq(["a1"])
        review2.resumable?.should be_false
      end

      it "确定性失败留痕但不阻断恢复裁决" do
        rr = ::Sebas::Orchestration::RunRecovery
        wf = rr_workflow("wf-review-f", [{id: "a0", replay: ""}])
        memos = {"action:run:wf-review-f:evt:a0" => "failed:boom"}
        review = rr.review_run("run:wf-review-f:evt", wf.actions, ->(key : String) { memos[key]? })
        review.failed_actions.should eq(["a0"])
        review.resumable?.should be_true
      end
    end

    describe "Run 结果三态" do
      it "unknown_result 产物含 outcome 键与复核清单" do
        rr = ::Sebas::Orchestration::RunRecovery
        review = ::Sebas::Orchestration::RunRecovery::Review.new(["a1"], ["a2"], [] of String)
        parsed = JSON.parse(rr.unknown_result(review))
        parsed["outcome"].as_s.should eq("outcome_unknown")
        parsed["pending_review"]["unknown_effects"].as_a.map(&.as_s).should eq(["a1"])
      end

      it "outcome_of：done/failed 直判；interrupted 带 outcome 键 = unknown；其余未定" do
        rr = ::Sebas::Orchestration::RunRecovery
        rr.outcome_of("done", nil).should eq(::Sebas::Orchestration::RunOutcome::Success)
        rr.outcome_of("failed", "boom").should eq(::Sebas::Orchestration::RunOutcome::Failed)
        rr.outcome_of("interrupted", rr.unknown_result(
          ::Sebas::Orchestration::RunRecovery::Review.new(["a1"], [] of String, [] of String)
        )).should eq(::Sebas::Orchestration::RunOutcome::OutcomeUnknown)
        rr.outcome_of("running", nil).should be_nil
        rr.outcome_of("interrupted", "plain text result").should be_nil
      end
    end

    describe "强杀恢复（验收）" do
      it "执行中途强杀后重启：effectful 中断不自动重放，同一 Run 不重复投递副作用" do
        store = rr_tmp_store
        tool = RecoverySideEffectTool.new
        engine = rr_engine(store, tool, ::Sebas::Orchestration::Ledger.new(store))
        wf = rr_workflow("wf-kill", [{id: "a0", replay: ""}, {id: "a1", replay: ""}, {id: "a2", replay: ""}])
        engine.register(wf)
        run_id = "run:wf-kill:evt-kill-1"

        # 崩溃现场（模拟强杀）：a0 已完成（memo done + checkpoint 推进）；
        # a1 effectful 执行中被打断（memo running——效应已发生一次、结果未知）；a2 未开始
        store.record_intent(run_id, "workflow_run", "wf-kill")
        store.finish_intent(run_id, "dispatched")
        store.create_task(run_id, "run")
        store.memo_put("action:#{run_id}:a0", "done:applied")
        store.memo_put("action:#{run_id}:a1", "running")
        store.checkpoint(run_id, 1)

        # 「重启」：重开库 + 新 engine（进程内记忆全丢）
        reopened = ::Sebas::Platform::Store::Store.new(store.path)
        tool2 = RecoverySideEffectTool.new
        engine2 = rr_engine(reopened, tool2, ::Sebas::Orchestration::Ledger.new(reopened))
        engine2.register(wf)

        resumed = engine2.resume_interrupted
        resumed.should eq(0)     # outcome_unknown 不自动续跑
        tool2.count.should eq(0) # 验收：同一 Run 不重复投递副作用

        task = reopened.task(run_id)
        task.status.should eq("interrupted") # 保持中断态待复核，不吞成 done
        ::Sebas::Orchestration::RunRecovery.outcome_of(
          task.status, reopened.task_result(run_id)
        ).should eq(::Sebas::Orchestration::RunOutcome::OutcomeUnknown)

        kinds = reopened.ledger_replay(run_id).map(&.kind)
        kinds.should contain("run.recover")         # 评估留痕
        kinds.should contain("run.outcome_unknown") # 结果留痕
        reopened.close
        store.close
      end

      it "safe 中断自动重跑收口；未开始动作按既有口径续跑" do
        store = rr_tmp_store
        wf = rr_workflow("wf-safe", [{id: "a0", replay: ""}, {id: "a1", replay: "safe"}, {id: "a2", replay: ""}])
        run_id = "run:wf-safe:evt-safe-1"
        store.record_intent(run_id, "workflow_run", "wf-safe")
        store.finish_intent(run_id, "dispatched")
        store.create_task(run_id, "run")
        store.memo_put("action:#{run_id}:a0", "done:applied")
        store.memo_put("action:#{run_id}:a1", "running")
        store.checkpoint(run_id, 1)

        reopened = ::Sebas::Platform::Store::Store.new(store.path)
        tool2 = RecoverySideEffectTool.new
        engine2 = rr_engine(reopened, tool2)
        engine2.register(wf)

        resumed = engine2.resume_interrupted
        resumed.should eq(1)
        tool2.count.should eq(2) # safe a1 重跑 + 未开始 a2 首跑；已完成 a0 经 memo 跳过
        task = reopened.task(run_id)
        task.status.should eq("done")
        task.phase.should eq(3)
        reopened.close
        store.close
      end

      it "复用 leases：租约被他人持有时不双续，释放后可续" do
        store = rr_tmp_store
        wf = rr_workflow("wf-lease", [{id: "a0", replay: "safe"}])
        run_id = "run:wf-lease:evt-lease-1"
        store.record_intent(run_id, "workflow_run", "wf-lease")
        store.finish_intent(run_id, "dispatched")
        store.create_task(run_id, "run")
        store.memo_put("action:#{run_id}:a0", "running")
        store.checkpoint(run_id, 0)

        reopened = ::Sebas::Platform::Store::Store.new(store.path)
        tool2 = RecoverySideEffectTool.new
        engine2 = rr_engine(reopened, tool2)
        engine2.register(wf)

        reopened.lease_acquire(run_id, "other-worker")
        engine2.resume_interrupted.should eq(0) # 他机持有 → 跳过
        reopened.task(run_id).status.should eq("interrupted")

        reopened.lease_release(run_id, "other-worker")
        engine2.resume_interrupted.should eq(1) # 释放后可续
        reopened.task(run_id).status.should eq("done")
        reopened.close
        store.close
      end

      it "outcome_unknown 标记终态保护：done 任务拒绝覆写" do
        store = rr_tmp_store
        store.create_task("t-done", "run")
        store.complete_task("t-done", "ok")
        expect_raises(::Sebas::Platform::Store::StoreError) do
          store.record_run_outcome_unknown("t-done", "{}")
        end
        store.task_result("t-done").should eq("ok") # 终态 result 未被覆写

        store.create_task("t-open", "run")
        store.record_run_outcome_unknown("t-open", %({"outcome": "outcome_unknown"}))
        store.task_result("t-open").to_s.should contain("outcome_unknown")
        store.close
      end

      it "memo 原子认领恰一胜（#350 review 意见①：接管竞态执行权封口）" do
        store = rr_tmp_store
        store.memo_insert?("claim:k", "running").should be_true
        store.memo_insert?("claim:k", "running").should be_false # 已有键：认领失败
        store.memo_get("claim:k").should eq("running")
        store.close
      end

      it "failed memo 拒绝恢复重跑，不重复副作用（#350 review 意见②：崩溃窗口封口）" do
        store = rr_tmp_store
        wf = rr_workflow("wf-refuse", [{id: "a0", replay: ""}])
        run_id = "run:wf-refuse:evt-refuse-1"
        store.record_intent(run_id, "workflow_run", "wf-refuse")
        store.finish_intent(run_id, "dispatched")
        store.create_task(run_id, "run")
        # 崩溃窗口现场：memo_replace(failed) 已落、fail_task 未及——恢复不得重跑
        store.memo_put("action:#{run_id}:a0", "failed:boom")

        reopened = ::Sebas::Platform::Store::Store.new(store.path)
        tool2 = RecoverySideEffectTool.new
        engine2 = rr_engine(reopened, tool2, ::Sebas::Orchestration::Ledger.new(reopened))
        engine2.register(wf)

        engine2.resume_interrupted
        tool2.count.should eq(0) # failed memo 不重跑：副作用零投递
        reopened.task(run_id).status.should eq("failed")
        reopened.ledger_replay(run_id).map(&.kind).should contain("action.retry_refused")
        reopened.close
        store.close
      end
    end
  end
end
