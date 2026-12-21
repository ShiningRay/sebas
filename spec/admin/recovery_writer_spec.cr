require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 恢复写服务 spec（M10-WP4 #832）：resume/retry/skip/cancel 的 guarded
# transition、与自动派发互斥（重复命令不产生并发 Attempt）、终态不可二次
# 处置、skip/cancel 不伪报原 Run 成功、写命令鉴权闭集。
#
# 命名空间独立于 recovery_dispatcher_spec（同轮运行不冲突）。

class RwFlakyTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize(@fail_times : Int32 = 0)
    super("rwflaky.hit", "rw flaky probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return ::Sebas::Tools::ToolResult.success("ok-#{n}") if n > @fail_times
    ::Sebas::Tools::ToolResult.fail("rwflaky boom #{n}", "rwflaky_transient",
      ::Sebas::Tools::ErrorCategory::Transient)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

RW_T0 = ::Time.utc(2026, 12, 20, 9, 0, 0)

def rw_tmp_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-rw-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rw_action(id : String, tool : String) : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, tool, "{}", "safe", "", "", 300)
end

def rw_workflow(id : String, actions, recovery = nil) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    actions, nil, nil, recovery)
end

def rw_transient : ::Sebas::Tools::ToolResult
  ::Sebas::Tools::ToolResult.fail("rwflaky boom", "rwflaky_transient",
    ::Sebas::Tools::ErrorCategory::Transient)
end

def rw_setup(store, wf, registry : ::Sebas::Tools::Registry? = nil) : {::Sebas::Orchestration::Engine, ::Sebas::Orchestration::RecoveryDispatcher, ::Sebas::Admin::Service::RecoveryWriteService, RwTimeBox}
  tools = registry || ::Sebas::Tools::Registry.new
  engine = ::Sebas::Orchestration::Engine.new(store,
    ::Sebas::Tools::Executor.new(tools, ::Sebas::Channels::Registry.new),
    ledger: ::Sebas::Orchestration::Ledger.new(store))
  engine.register(wf)
  box = RwTimeBox.new(RW_T0)
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
    ::Sebas::Orchestration::Ledger.new(store), clock: -> { box.now }, jitter: -> { 0.0 })
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, a : ::Sebas::Orchestration::DSL::Action, r : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, a, r)
  end
  writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, dispatcher,
    ::Sebas::Orchestration::Ledger.new(store))
  {engine, dispatcher, writer, box}
end

def rw_id(store, orig : String, action_id : String) : String
  store.run_recovery_identity(orig, action_id)[0]
end

def rw_wait_terminal(store, run_id, seconds : Time::Span = 5.seconds) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if %w[done failed].includes?(store.task_status?(run_id).to_s)
    sleep 20.milliseconds
  end
  %w[done failed].includes?(store.task_status?(run_id).to_s)
end

def rw_wait_until(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

# 可变时钟盒（recovery_dispatcher_spec 同款；本文件独立定义避免跨文件冲突）
class RwTimeBox
  property now : ::Time

  def initialize(@now)
  end
end

module Sebas
  describe "recovery write service (M10-WP4 #832)" do
    it "resume：waiting_user 补凭据后派发 Attempt，从原记录继续（§9）" do
      store = rw_tmp_store
      flaky = RwFlakyTool.new(0)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rw_workflow("wf-rw-resume", [rw_action("probe", "rwflaky.hit")])
      _engine, dispatcher, writer, _box = rw_setup(store, wf, registry)
      rid = rw_id(store, "run:wf-rw-resume:evt-1", "probe")

      # needs_user 失败 → waiting_user（无自动唤醒）
      dispatcher.on_action_failed(wf, "run:wf-rw-resume:evt-1", rw_action("probe", "rwflaky.hit"),
        ::Sebas::Tools::ToolResult.fail("need creds", "auth_missing", ::Sebas::Tools::ErrorCategory::NeedsUser))
      store.create_task("run:wf-rw-resume:evt-1", "run", payload: %({"workflow": "wf-rw-resume"}))
      store.fail_task("run:wf-rw-resume:evt-1", "action probe failed: need creds")
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("waiting_user")

      # 用户补凭据后显式 resume → 派发 Attempt（不弹回 waiting_user）
      result = writer.resume(rid, "operator-1")
      result.ok?.should be_true
      rw_wait_terminal(store, "run:wf-rw-resume:evt-1:replay:1").should be_true
      store.task_status?("run:wf-rw-resume:evt-1:replay:1").should eq("done")
      flaky.call_count.should eq(1) # 原不重跑；Attempt 恰一次

      # 套件收口：Attempt 成功 → 恢复记录终局；终态二次 resume/retry → 404
      _box.now = RW_T0 + 500.seconds # watch due 之后（resume 的 now=box 时钟）
      dispatcher.dispatch_due.should eq(1)
      store.run_recovery(rid).should be_nil
      writer.retry(rid, "operator-1").status.should eq(404)
      store.close
    end

    it "resume 仅 waiting_user；他态 409（#832 语义闭集）" do
      store = rw_tmp_store
      wf = rw_workflow("wf-rw-409", [rw_action("probe", "rwflaky.hit")])
      _engine, dispatcher, writer, _box = rw_setup(store, wf)

      rid = rw_id(store, "run:wf-rw-409:evt-2", "probe")
      dispatcher.on_action_failed(wf, "run:wf-rw-409:evt-2", rw_action("probe", "rwflaky.hit"), rw_transient)
      store.create_task("run:wf-rw-409:evt-2", "run", payload: %({"workflow": "wf-rw-409"}))
      store.fail_task("run:wf-rw-409:evt-2", "failed")
      # retry_wait 态 resume → 409
      result = writer.resume(rid, "op")
      result.status.should eq(409)
      result.error.to_s.should contain("仅适用于 waiting_user")
      store.close
    end

    it "retry needs_attention 派发（用户权威重试）；恒败下记录停留 needs_attention" do
      store = rw_tmp_store
      flaky = RwFlakyTool.new(99) # 恒 transient
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rw_workflow("wf-rw-retry", [rw_action("probe", "rwflaky.hit")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 2))
      engine, dispatcher, writer, box = rw_setup(store, wf, registry)
      orig = "run:wf-rw-retry:evt-3"
      rid = rw_id(store, orig, "probe")
      engine.run_sync(wf, "evt-3").ok?.should be_false
      box.now = RW_T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1)
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      rw_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }
      box.now = RW_T0 + 62.seconds
      dispatcher.dispatch_due.should eq(1) # 谱系=2 ≥ 预算 → needs_attention
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")

      # 用户 retry → 派发（预算外的用户权威重试）
      result = writer.retry(rid, "operator-2")
      result.ok?.should be_true
      rw_wait_terminal(store, "#{orig}:replay:2").should be_true
      flaky.call_count.should eq(3) # 原+1+用户 retry 恰三次

      # Attempt 终局后记录回 watch；恒败工具下重裁决仍 needs_attention
      # （记录不清除——后续用户处置归 skip/cancel）
      box.now = RW_T0 + 400.seconds
      dispatcher.dispatch_due.should eq(1)
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")
      store.close
    end

    it "skip：终态后不再自动派发且不伪报原 Run 成功（#832 验收）" do
      store = rw_tmp_store
      flaky = RwFlakyTool.new(99)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rw_workflow("wf-rw-skip", [rw_action("probe", "rwflaky.hit")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 2))
      engine, dispatcher, writer, box = rw_setup(store, wf, registry)
      orig = "run:wf-rw-skip:evt-4"
      rid = rw_id(store, orig, "probe")
      engine.run_sync(wf, "evt-4").ok?.should be_false

      # 预算耗尽进 needs_attention
      box.now = RW_T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1)
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      rw_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }
      box.now = RW_T0 + 62.seconds
      dispatcher.dispatch_due.should eq(1)
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")

      # skip → skipped；原 Run 保持 failed（不伪报成功）
      result = writer.skip(rid, "operator-3")
      result.ok?.should be_true
      store.task_status?(orig).should eq("failed")
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("skipped")

      # 终态后不再自动派发（到期扫描不可达）
      box.now = RW_T0 + 3600.seconds
      dispatcher.dispatch_due.should eq(0)
      flaky.call_count.should eq(2)
      # 二次处置：终态不可再迁移 → 409
      result2 = writer.skip(rid, "operator-3")
      result2.status.should eq(409)
      store.close
    end

    it "cancel → superseded；在途（claimed）处置 409（并发互斥）" do
      store = rw_tmp_store
      flaky = RwFlakyTool.new(99)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rw_workflow("wf-rw-cancel", [rw_action("probe", "rwflaky.hit")])
      engine, dispatcher, writer, box = rw_setup(store, wf, registry)
      orig = "run:wf-rw-cancel:evt-5"
      rid = rw_id(store, orig, "probe")
      engine.run_sync(wf, "evt-5").ok?.should be_false

      # 在途（手工模拟他者认领）→ cancel 409（并发互斥）
      box.now = RW_T0 + 31.seconds
      store.claim_run_recovery(rid, "auto-worker", 60.seconds, box.now).should be_true
      result = writer.cancel(rid, "operator-4")
      result.status.should eq(409)
      result.error.to_s.should contain("在途")
      store.task_status?(orig).should eq("failed")

      # 正常自动流：租约过期重扫续派（默认预算 3，两轮 attempt 后第三轮裁决）
      box.now = RW_T0 + 130.seconds
      dispatcher.dispatch_due.should eq(1)
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      rw_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }
      box.now = RW_T0 + 200.seconds
      dispatcher.dispatch_due.should eq(1) # 谱系=2 < 3 → attempt2 派发（watch）
      rw_wait_terminal(store, "#{orig}:replay:2").should be_true
      rw_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 3 }
      box.now = RW_T0 + 400.seconds
      dispatcher.dispatch_due.should eq(1) # 谱系=3 ≥ 3 → needs_attention
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")

      # cancel → superseded；后续不可达
      result2 = writer.cancel(rid, "operator-4")
      result2.ok?.should be_true
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("superseded")
      box.now = RW_T0 + 4000.seconds
      dispatcher.dispatch_due.should eq(0)
      flaky.call_count.should eq(3)
      store.close
    end

    it "写命令鉴权闭集：四个 recoveries 写命令均要求认证（CWE-306 口径）" do
      %w[recoveries.resume recoveries.retry recoveries.skip recoveries.cancel].each do |cmd|
        ::Sebas::Admin::Service::Commands.known?(cmd).should be_true
        ::Sebas::Admin::Service::Commands.auth_required?(cmd).should be_true
      end
    end
  end
end
