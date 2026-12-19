require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 恢复派发器 spec（M10-WP3 #831）：Engine 接线、到期扫描、Attempt 谱系对账、
# 预算与互斥、故障注入窗口与端到端闭环。时钟/抖动全注入——无真实退避等待；
# 异步 Attempt 终态短窗轮询（run_replay_spec 同款口径）。

# 瞬态故障工具：前 fail_times 次调用返回 transient 结构化错误，其后成功；
# 记录调用次数（端到端「两次 transient 后第三次成功」的观测口径）。
class FlakyTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize(@fail_times : Int32 = 2)
    super("flaky.hit", "flaky probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return ::Sebas::Tools::ToolResult.success("ok-#{n}") if n > @fail_times
    ::Sebas::Tools::ToolResult.fail("flaky boom #{n}", "flaky_transient",
      ::Sebas::Tools::ErrorCategory::Transient)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

# 恒败 permanent 工具（拒绝自动重试路径的观测口径）。
class DeadTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize
    super("dead.hit", "always permanent", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @mutex.synchronize { @calls += 1 }
    ::Sebas::Tools::ToolResult.fail("no such action", "dead_permanent",
      ::Sebas::Tools::ErrorCategory::Permanent)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

# 门控工具：前两次调用瞬态失败；第三次起等放行（放行即成功，10s 超时防挂死
# 返回瞬态失败）——在途窗口的确定性制造（Attempt fiber 真实停在工具执行中）。
class GatedTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new
  @release = Atomic(Bool).new(false)

  def initialize
    super("gated.hit", "gated probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return gated_fail if n <= 2
    deadline = Time.instant + 10.seconds
    until @release.get || Time.instant > deadline
      sleep 10.milliseconds
    end
    @release.get ? ::Sebas::Tools::ToolResult.success("released") : gated_fail
  end

  def release : Nil
    @release.set(true)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end

  private def gated_fail : ::Sebas::Tools::ToolResult
    ::Sebas::Tools::ToolResult.fail("gated boom", "gated_transient",
      ::Sebas::Tools::ErrorCategory::Transient)
  end
end

T0 = ::Time.utc(2026, 12, 19, 12, 0, 0)

# 可变时钟盒：测试在派发间隙前移注入时钟（不等待真实退避）。
class TimeBox
  property now : ::Time

  def initialize(@now)
  end
end

def rec_tmp_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-recovery-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rec_wait_terminal(store, run_id, seconds : Time::Span = 5.seconds) : Bool
  rec_wait_until(seconds) { %w[done failed].includes?(store.task_status?(run_id).to_s) }
end

def rec_wait_until(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

def rec_action(id : String, tool : String, replay : String = "safe",
               key : String = "") : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, tool, "{}", replay, key, "", 300)
end

def rec_workflow(id : String, actions, recovery = nil) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    actions, nil, nil, recovery)
end

# 装配（gateway 同款）：注册表 + Engine + Ledger + 派发器闭包桥接；时钟走盒。
def rec_setup(store, wf, registry : ::Sebas::Tools::Registry? = nil) : {::Sebas::Orchestration::Engine, ::Sebas::Orchestration::RecoveryDispatcher, TimeBox}
  tools = registry || ::Sebas::Tools::Registry.new
  engine = ::Sebas::Orchestration::Engine.new(store,
    ::Sebas::Tools::Executor.new(tools, ::Sebas::Channels::Registry.new),
    ledger: ::Sebas::Orchestration::Ledger.new(store))
  engine.register(wf)
  box = TimeBox.new(T0)
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
    ::Sebas::Orchestration::Ledger.new(store), clock: -> { box.now }, jitter: -> { 0.0 })
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, a : ::Sebas::Orchestration::DSL::Action, r : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, a, r)
  end
  {engine, dispatcher, box}
end

def rec_id(store, orig : String, action_id : String) : String
  store.run_recovery_identity(orig, action_id)[0]
end

def rec_transient : ::Sebas::Tools::ToolResult
  ::Sebas::Tools::ToolResult.fail("flaky boom", "flaky_transient",
    ::Sebas::Tools::ErrorCategory::Transient)
end

module Sebas
  describe "recovery dispatcher (M10-WP3 #831)" do
    it "transient+safe 失败落 retry_wait 记录，due=起始退避 30s（§7）" do
      store = rec_tmp_store
      flaky = FlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-a", [rec_action("probe", "flaky.hit")])
      engine, _dispatcher, _box = rec_setup(store, wf, registry)

      engine.run_sync(wf, "evt-a1").ok?.should be_false
      orig = "run:wf-a:evt-a1"
      row = store.run_recovery(rec_id(store, orig, "probe")).should_not be_nil
      row.state.should eq("retry_wait")
      row.due_at.should eq((T0 + 30.seconds).to_rfc3339)
      row.payload.error_code.should eq("flaky_transient")
      row.payload.error_category.should eq("transient")
      row.payload.attempts.should eq(1)
      row.payload.original_run_id.should eq(orig)
      store.close
    end

    it "permanent / 未分类 / 未标注 replay：不落恢复记录（行为与未接恢复一致）" do
      store = rec_tmp_store
      dead = DeadTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(dead)
      wf = rec_workflow("wf-b", [rec_action("probe", "dead.hit")])
      engine, dispatcher, _box = rec_setup(store, wf, registry)

      engine.run_sync(wf, "evt-b1").ok?.should be_false
      store.run_recoveries.should be_empty # permanent 不落记录
      dead.call_count.should eq(1)

      # 未分类错误（category nil）：fail-closed 不落记录
      dispatcher.on_action_failed(wf, "run:wf-b:evt-x",
        rec_action("probe", "flaky.hit"), ::Sebas::Tools::ToolResult.error("unclassified"))
      # 未标注 replay 的 transient：fail-closed 不落记录
      dispatcher.on_action_failed(wf, "run:wf-b:evt-y",
        rec_action("probe", "flaky.hit", replay: ""), rec_transient)
      store.run_recoveries.should be_empty
      store.close
    end

    it "needs_user / outcome_unknown 落 waiting_user（无自动唤醒，不烧预算）" do
      store = rec_tmp_store
      wf = rec_workflow("wf-c", [rec_action("probe", "flaky.hit")])
      _engine, dispatcher, _box = rec_setup(store, wf)

      dispatcher.on_action_failed(wf, "run:wf-c:evt-c1", rec_action("probe", "flaky.hit"),
        ::Sebas::Tools::ToolResult.fail("need creds", "auth_missing", ::Sebas::Tools::ErrorCategory::NeedsUser))
      dispatcher.on_action_failed(wf, "run:wf-c:evt-c2", rec_action("probe", "flaky.hit"),
        ::Sebas::Tools::ToolResult.fail("interrupted: mid", "interrupted", ::Sebas::Tools::ErrorCategory::OutcomeUnknown))
      rows = store.run_recoveries
      rows.size.should eq(2)
      rows.all? { |row| row.state == "waiting_user" }.should be_true
      rows.all? { |row| row.due_at.nil? }.should be_true
      dispatcher.dispatch_due.should eq(0) # 无唤醒记录不进到期扫描
      store.close
    end

    it "显式禁用恢复的 workflow 不落记录（§14 兼容面）" do
      store = rec_tmp_store
      flaky = FlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-off", [rec_action("probe", "flaky.hit")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(false, 3))
      engine, _dispatcher, _box = rec_setup(store, wf, registry)

      engine.run_sync(wf, "evt-off").ok?.should be_false
      store.run_recoveries.should be_empty
      store.close
    end

    it "同因复发只刷新失败事实，不另开记录（§5 同一组合至多一条）" do
      store = rec_tmp_store
      wf = rec_workflow("wf-refresh", [rec_action("probe", "flaky.hit")])
      _engine, dispatcher, _box = rec_setup(store, wf)

      orig = "run:wf-refresh:evt-d"
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"), rec_transient)
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"),
        ::Sebas::Tools::ToolResult.fail("flaky boom 2", "flaky_timeout", ::Sebas::Tools::ErrorCategory::Transient))
      rows = store.run_recoveries
      rows.size.should eq(1)
      rows.first.payload.error_code.should eq("flaky_timeout") # 后到事实覆盖
      rows.first.state.should eq("retry_wait")                 # 调度态不被刷新扰动
      store.close
    end

    it "端到端：两次 transient 后第三次成功；原审计完整；谱系 parent_id 连原 Run" do
      store = rec_tmp_store
      flaky = FlakyTool.new(2)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-e2e", [rec_action("probe", "flaky.hit")])
      engine, dispatcher, box = rec_setup(store, wf, registry)

      orig = "run:wf-e2e:evt-e2e"
      engine.run_sync(wf, "evt-e2e").ok?.should be_false # 第 1 次执行失败
      flaky.call_count.should eq(1)
      rid = rec_id(store, orig, "probe")

      # 原失败审计完整：memo failed + 任务 failed + 账本 action.failed
      store.memo_get("action:#{orig}:probe").to_s.starts_with?("failed:").should be_true
      store.task_status?(orig).should eq("failed")

      box.now = T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1) # Attempt 1 派发（谱系=1 < 预算 3）
      rec_wait_terminal(store, "#{orig}:replay:1").should be_true
      rec_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 } # Engine 刷新落定
      store.task_status?("#{orig}:replay:1").should eq("failed")              # 第 2 次执行失败
      flaky.call_count.should eq(2)
      store.task("#{orig}:replay:1").parent_id.should eq(orig) # §5 Attempt 谱系

      box.now = T0 + 62.seconds            # watch 到期（派发时 T0+31 + 30s watch）
      dispatcher.dispatch_due.should eq(1) # Attempt 2 派发（谱系=2 < 3）
      rec_wait_terminal(store, "#{orig}:replay:2").should be_true
      rec_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 3 }
      store.task_status?("#{orig}:replay:2").should eq("done") # 第 3 次执行成功
      flaky.call_count.should eq(3)

      box.now = T0 + 93.seconds
      dispatcher.dispatch_due.should eq(1)                     # 谱系 done → 恢复收口
      store.run_recoveries(active_only: false).should be_empty # done 清 payload 退出恢复视图
      store.run_recovery(rid).should be_nil

      kinds = ::Sebas::Orchestration::Ledger.new(store).replay(orig).map(&.kind)
      kinds.should contain("action.failed") # 原 Run 失败审计保留
      kinds.should contain("recovery.created")
      kinds.count("recovery.attempt_started").should eq(2)
      kinds.should contain("recovery.resolved")
      store.close
    end

    it "预算：workflow max_attempts=2 时谱系 2 次后转 needs_attention 不再派发" do
      store = rec_tmp_store
      flaky = FlakyTool.new(99) # 恒 transient
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-budget", [rec_action("probe", "flaky.hit")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 2))
      engine, dispatcher, box = rec_setup(store, wf, registry)

      orig = "run:wf-budget:evt-b"
      engine.run_sync(wf, "evt-b").ok?.should be_false # 尝试 1
      rid = rec_id(store, orig, "probe")
      box.now = T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1) # 尝试 2（谱系=1 < 2）
      rec_wait_terminal(store, "#{orig}:replay:1").should be_true
      rec_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }
      store.task_status?("#{orig}:replay:1").should eq("failed")
      flaky.call_count.should eq(2)

      box.now = T0 + 62.seconds
      dispatcher.dispatch_due.should eq(1) # 谱系=2 ≥ 预算 → needs_attention
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")
      box.now = T0 + 600.seconds
      dispatcher.dispatch_due.should eq(0) # needs_attention 无自动唤醒
      flaky.call_count.should eq(2)        # 不再派发
      store.close
    end

    it "重启持久：到期计划在重启后仍派发，逻辑目标只有一个（replay:1）" do
      store = rec_tmp_store
      path = store.path
      flaky = FlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-r", [rec_action("probe", "flaky.hit")])
      engine, _dispatcher, _box = rec_setup(store, wf, registry)
      engine.run_sync(wf, "evt-r").ok?.should be_false
      store.close

      # 「重启」：重开库、重建 engine 与派发器（新实例、同持久层）
      reopened = ::Sebas::Platform::Store::Store.new(path)
      flaky2 = FlakyTool.new(0)
      registry2 = ::Sebas::Tools::Registry.new
      registry2.register(flaky2)
      engine2 = ::Sebas::Orchestration::Engine.new(reopened,
        ::Sebas::Tools::Executor.new(registry2, ::Sebas::Channels::Registry.new),
        ledger: ::Sebas::Orchestration::Ledger.new(reopened))
      engine2.register(wf)
      box2 = TimeBox.new(T0 + 31.seconds)
      dispatcher2 = ::Sebas::Orchestration::RecoveryDispatcher.new(reopened, engine2,
        ::Sebas::Orchestration::Ledger.new(reopened), clock: -> { box2.now }, jitter: -> { 0.0 })
      dispatcher2.dispatch_due.should eq(1)
      rec_wait_terminal(reopened, "run:wf-r:evt-r:replay:1").should be_true
      reopened.task_status?("run:wf-r:evt-r:replay:1").should eq("done")
      flaky2.call_count.should eq(1) # 只有本次 Attempt 执行；原 Run 不重跑
      reopened.close
    end

    it "故障注入：认领后崩溃（租约过期）→ 重扫对账续派，不双发" do
      store = rec_tmp_store
      flaky = FlakyTool.new(1) # 原 Run 失败，Attempt 直接成功
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-crash", [rec_action("probe", "flaky.hit")])
      engine, dispatcher, box = rec_setup(store, wf, registry)
      orig = "run:wf-crash:evt-x"
      engine.run_sync(wf, "evt-x").ok?.should be_false
      rid = rec_id(store, orig, "probe")

      # 窗口：他者认领后「崩溃」（租约到点，Attempt 未创建）
      box.now = T0 + 31.seconds # 到期先于认领（due T0+30）
      store.claim_run_recovery(rid, "dead-worker", 60.seconds, box.now).should be_true
      dispatcher.dispatch_due.should eq(0) # 活租约：不动他者认领
      store.task_status?("#{orig}:replay:1").should be_nil
      box.now = T0 + 130.seconds # 租约过期重扫（claim 过期窗口）
      dispatcher.dispatch_due.should eq(1)
      rec_wait_terminal(store, "#{orig}:replay:1").should be_true
      store.task_status?("#{orig}:replay:1").should eq("done")
      flaky.call_count.should eq(2) # 原 Run 1 次 + 唯一 Attempt 1 次，无双发
      store.close
    end

    it "故障注入：Attempt 在途重复扫描不双发（谱系在途即 watch），终局正确收口" do
      store = rec_tmp_store
      gated = GatedTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(gated)
      wf = rec_workflow("wf-guard", [rec_action("probe", "gated.hit")])
      engine, dispatcher, box = rec_setup(store, wf, registry)
      orig = "run:wf-guard:evt-g"
      rid = rec_id(store, orig, "probe")
      engine.run_sync(wf, "evt-g").ok?.should be_false # 第 1 次执行失败
      box.now = T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1) # Attempt 1 派发
      rec_wait_terminal(store, "#{orig}:replay:1").should be_true
      rec_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }
      store.task_status?("#{orig}:replay:1").should eq("failed")

      box.now = T0 + 62.seconds
      dispatcher.dispatch_due.should eq(1)     # Attempt 2 派发（fiber 停在工具里）
      rec_wait_until { gated.call_count == 3 } # 在途窗口确已进入
      box.now = T0 + 200.seconds
      dispatcher.dispatch_due.should eq(1)                 # watch 轮询：在途不派发
      store.task_status?("#{orig}:replay:3").should be_nil # 未抢跑第三个 Attempt
      gated.release
      rec_wait_terminal(store, "#{orig}:replay:2").should be_true
      store.task_status?("#{orig}:replay:2").should eq("done") # 第 3 次执行成功
      box.now = T0 + 400.seconds
      dispatcher.dispatch_due.should eq(1) # 谱系 done → 收口
      store.run_recovery(rid).should be_nil
      gated.call_count.should eq(3) # 总执行 3 次（两次 transient 后第三次成功）
      store.close
    end

    it "派发前置复核：effectful 缺幂等键 → 不自动重放转 needs_attention（验收④）" do
      store = rec_tmp_store
      flaky = FlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      # send 动作 effectful 无键（未执行到——run 在 probe 失败）；自动重放会跨越它
      wf = rec_workflow("wf-block", [rec_action("probe", "flaky.hit"), rec_action("send", "message.send", "effectful")])
      engine, dispatcher, box = rec_setup(store, wf, registry)
      orig = "run:wf-block:evt-k"
      engine.run_sync(wf, "evt-k").ok?.should be_false
      box.now = T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1)
      row = store.run_recovery(rec_id(store, orig, "probe")).should_not be_nil
      row.state.should eq("needs_attention")
      store.task_status?("#{orig}:replay:1").should be_nil # 未派发
      kinds = ::Sebas::Orchestration::Ledger.new(store).replay(orig).map(&.kind)
      kinds.should contain("recovery.needs_attention")
      flaky.call_count.should eq(1)
      store.close
    end

    it "手工 replay 互斥：waiting_user / 他者持有 / 在途谱系拒绝；needs_attention 可认领派发" do
      store = rec_tmp_store
      flaky = FlakyTool.new(0)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = rec_workflow("wf-m", [rec_action("probe", "flaky.hit")])
      engine, dispatcher, box = rec_setup(store, wf, registry)
      writer = ::Sebas::Admin::Service::RunReplayWriter.new(store, engine)

      # ① waiting_user：手工 replay 拒绝（须先 resume，§5 离开条件）
      orig = "run:wf-m:evt-m1"
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"),
        ::Sebas::Tools::ToolResult.fail("need creds", "auth_missing", ::Sebas::Tools::ErrorCategory::NeedsUser))
      store.create_task(orig, "run", payload: %({"workflow": "wf-m"}))
      store.fail_task(orig, "action probe failed: need creds")
      result = writer.replay(orig, "tester")
      result.status.should eq(409)
      result.error.to_s.should contain("等待用户")
      flaky.call_count.should eq(0)

      # ② 他者持有（claimed 活租约）：拒绝
      orig = "run:wf-m:evt-m2"
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"), rec_transient)
      store.create_task(orig, "run", payload: %({"workflow": "wf-m"}))
      store.fail_task(orig, "failed")
      rid2 = rec_id(store, orig, "probe")
      store.claim_run_recovery(rid2, "auto-worker", 60.seconds, T0 + 31.seconds).should be_true
      result2 = writer.replay(orig, "tester")
      result2.status.should eq(409)
      result2.error.to_s.should contain("在途")
      flaky.call_count.should eq(0)

      # ③ 在途谱系（既有 replay 未终态）：拒绝
      orig = "run:wf-m:evt-m3"
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"), rec_transient)
      store.create_task(orig, "run", payload: %({"workflow": "wf-m"}))
      store.fail_task(orig, "failed")
      store.create_task("#{orig}:replay:1", "run", parent_id: orig) # running 在途
      result3 = writer.replay(orig, "tester")
      result3.status.should eq(409)
      result3.error.to_s.should contain("在途")
      flaky.call_count.should eq(0)

      # ④ needs_attention（用户 retry 语义）：认领派发，记录回 watch
      orig = "run:wf-m:evt-m4"
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"), rec_transient)
      store.create_task(orig, "run", payload: %({"workflow": "wf-m"}))
      store.fail_task(orig, "failed")
      store.create_task("#{orig}:replay:1", "run", parent_id: orig)
      store.fail_task("#{orig}:replay:1", "x")
      store.create_task("#{orig}:replay:2", "run", parent_id: orig)
      store.fail_task("#{orig}:replay:2", "x")
      rid4 = rec_id(store, orig, "probe")
      # 失败事实刷新到位（模拟 Engine 刷新已落，谱系=3）
      dispatcher.on_action_failed(wf, orig, rec_action("probe", "flaky.hit"), rec_transient)
      box.now = T0 + 31.seconds
      # 同轮扫描还含 ③ 的 watch 轮询（在途），断言 ≥1 并核对 ④ 终态
      dispatcher.dispatch_due.should be >= 1
      store.run_recovery(rid4).try(&.state).should eq("needs_attention")
      result4 = writer.replay(orig, "tester")
      result4.status.should eq(200)
      rec_wait_terminal(store, "#{orig}:replay:3").should be_true
      store.task_status?("#{orig}:replay:3").should eq("done")      # flaky(0) 直接成功
      store.run_recovery(rid4).try(&.state).should eq("retry_wait") # 手工派发后回 watch
      store.close
    end
  end
end
