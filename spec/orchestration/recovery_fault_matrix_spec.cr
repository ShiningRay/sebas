require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 恢复故障矩阵与端到端串联 spec（M10-WP7 #835，unattended-recovery.md
# §13–§15）。WP1–WP6 各域用例之外，本文件钉住跨域组合缺口：九项验收主线
# 中「中途重启续跑」「401 凭据更新续跑」「全 Attempt 审计连续」「预算耗尽
# 通知串联」「等待用户不占扫描与恢复权限面」「通知/LLM 输入脱敏」六面，
# 以及 #834 deadline 传播的 dispatcher 级证据。时钟/抖动全注入，无真实退避
# 等待。收口模型：Attempt 异步 spawn，恢复记录沿 retry_wait→claim→谱系对账
# 循环推进——每步收口都要下一轮 dispatch_due 扫描（fm_scan_until 推时钟
# 步进 WATCH_INTERVAL=30s 反复扫描）。助手自含（Fm*/fm_ 前缀），不跨文件
# 依赖。

# 瞬态工具：前 fail_times 次返回 transient 结构化错误，其后成功。
class FmFlakyTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize(@fail_times : Int32 = 1)
    super("fm.flaky", "fault matrix flaky probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return ::Sebas::Tools::ToolResult.success("ok-#{n}") if n > @fail_times
    ::Sebas::Tools::ToolResult.fail("fm flaky #{n}", "fm_transient",
      ::Sebas::Tools::ErrorCategory::Transient)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

# 凭据工具：首次 needs_user（401 口径），其后成功——「凭据更新后可从原
# 记录继续」的观测口径。
class FmCredTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize(@fail_times : Int32 = 1)
    super("fm.cred", "credential probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return ::Sebas::Tools::ToolResult.success("authed-#{n}") if n > @fail_times
    ::Sebas::Tools::ToolResult.fail("401 unauthorized", "auth_401",
      ::Sebas::Tools::ErrorCategory::NeedsUser)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

FM_T0 = ::Time.utc(2026, 12, 21, 9, 0, 0)

class FmTimeBox
  property now : ::Time

  def initialize(@now)
  end
end

# 捕获 prompt 的脚本化 provider（§14「LLM 输入脱敏」的观测口径）。
class FmPromptProvider < ::Sebas::Providers::Provider
  getter prompts : Array(String)

  def initialize(@script : String)
    super("fake/fm-replan")
    @prompts = [] of String
    @mutex = Mutex.new
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @mutex.synchronize do
      @prompts << messages.map(&.content).join("\n---\n")
    end
    ::Sebas::Providers::Completion.new(@script, nil)
  end
end

def fm_tmp_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-fm-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def fm_wait_until(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

def fm_scan_until(box : FmTimeBox, dispatcher : ::Sebas::Orchestration::RecoveryDispatcher,
                  seconds : Time::Span = 10.seconds, &cond : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    box.now = box.now + 30.seconds # WATCH_INTERVAL 步进：驱动 claim/对账循环
    dispatcher.dispatch_due
    return true if cond.call
    sleep 20.milliseconds
  end
  cond.call
end

# 完成收口判据：记录完成后 payload 清空、单读不可见（run_recovery → nil），
# 终局以账本 `recovery.resolved` 锚定（process 落 done 分支的唯一写点）。
def fm_resolved?(store, orig : String) : Bool
  ::Sebas::Orchestration::Ledger.new(store).replay(orig).any?(&.kind.==("recovery.resolved"))
end

def fm_action(id : String, tool : String, replay : String = "safe",
              key : String = "", args : String = "{}") : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, tool, args, replay, key, "", 300)
end

def fm_workflow(id : String, actions, recovery = nil) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    actions, nil, nil, recovery)
end

# 装配（gateway 同款，recovery_dispatcher_spec 口径）：时钟走盒，无真实退避。
def fm_setup(store, wf, registry : ::Sebas::Tools::Registry,
             notifier : ::Sebas::Orchestration::RecoveryNotifier? = nil,
             replan_provider : ::Sebas::Providers::Provider? = nil) : {::Sebas::Orchestration::Engine, ::Sebas::Orchestration::RecoveryDispatcher, FmTimeBox}
  engine = ::Sebas::Orchestration::Engine.new(store,
    ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new),
    ledger: ::Sebas::Orchestration::Ledger.new(store))
  engine.register(wf)
  box = FmTimeBox.new(FM_T0)
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
    ::Sebas::Orchestration::Ledger.new(store), clock: -> { box.now }, jitter: -> { 0.0 },
    notifier: notifier, replan_provider: replan_provider)
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, a : ::Sebas::Orchestration::DSL::Action, r : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, a, r)
  end
  {engine, dispatcher, box}
end

def fm_id(store, orig : String, action_id : String) : String
  store.run_recovery_identity(orig, action_id)[0]
end

module Sebas
  describe "recovery fault matrix & e2e (M10-WP7 #835)" do
    it "主线①组合：两次 transient 中途重启续跑，第三次成功，谱系恰三" do
      store = fm_tmp_store
      flaky = FmFlakyTool.new(2)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = fm_workflow("fm-w1", [fm_action("probe", "fm.flaky")])
      engine, _d1, box = fm_setup(store, wf, registry)

      engine.run_sync(wf, "evt-w1").ok?.should be_false
      orig = "run:fm-w1:evt-w1"
      rid = fm_id(store, orig, "probe")
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("retry_wait")
      row.payload.attempts.should eq(1)
      store.run_recoveries.size.should eq(1) # 同一组合至多一条记录（首次失败即验）

      # 「重启」：新派发器实例共享同一 store——持久计划不丢。
      box.now = FM_T0 + 31.seconds
      dispatcher2 = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
        ::Sebas::Orchestration::Ledger.new(store), clock: -> { box.now }, jitter: -> { 0.0 })
      dispatcher2.dispatch_due.should be >= 1
      fm_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }.should be_true
      flaky.call_count.should eq(2)

      # 第 2 次 transient → 退避后第 3 次成功；收口以账本 resolved 锚定
      # （完成后 payload 清空，恢复行不再单读可见）。
      fm_scan_until(box, dispatcher2) { flaky.call_count == 3 }.should be_true
      fm_scan_until(box, dispatcher2) { fm_resolved?(store, orig) }.should be_true
      store.run_recovery(rid).should be_nil
      store.attempt_runs(orig).map(&.id).should eq([orig, "#{orig}:replay:1", "#{orig}:replay:2"])
      store.close
    end

    it "主线②：401 needs_user 等待用户不进扫描，凭据更新后 resume 从原记录续跑" do
      store = fm_tmp_store
      cred = FmCredTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(cred)
      wf = fm_workflow("fm-w2", [fm_action("probe", "fm.cred")])
      engine, dispatcher, box = fm_setup(store, wf, registry)
      writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, dispatcher,
        ::Sebas::Orchestration::Ledger.new(store))

      engine.run_sync(wf, "evt-w2").ok?.should be_false
      orig = "run:fm-w2:evt-w2"
      rid = fm_id(store, orig, "probe")
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("waiting_user")
      row.payload.error_code.should eq("auth_401")

      # 等待用户不占执行 worker：时钟大幅前移也不进到期扫描。
      box.now = FM_T0 + 1.hour
      dispatcher.dispatch_due.should eq(0)
      cred.call_count.should eq(1)

      # 凭据更新（模拟）：显式 resume 从原记录派发 Attempt。
      writer.resume(rid, "operator").ok?.should be_true
      fm_wait_until { cred.call_count == 2 }.should be_true
      fm_scan_until(box, dispatcher) { fm_resolved?(store, orig) }.should be_true
      store.run_recovery(rid).should be_nil
      store.attempt_runs(orig).map(&.id).should eq([orig, "#{orig}:replay:1"])
      store.close
    end

    it "主线④：全 Attempt 审计连续——谱系 id 链与账本事件完整、恢复身份稳定" do
      store = fm_tmp_store
      flaky = FmFlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = fm_workflow("fm-w4", [fm_action("probe", "fm.flaky")])
      engine, dispatcher, box = fm_setup(store, wf, registry)

      engine.run_sync(wf, "evt-w4").ok?.should be_false
      orig = "run:fm-w4:evt-w4"
      rid = fm_id(store, orig, "probe")
      row = store.run_recovery(rid).should_not be_nil
      row.payload.original_run_id.should eq(orig)
      row.payload.action_id.should eq("probe")
      ledger_kinds = ::Sebas::Orchestration::Ledger.new(store).replay(orig).map(&.kind)
      ledger_kinds.should contain("recovery.decision")

      box.now = FM_T0 + 31.seconds
      dispatcher.dispatch_due.should be >= 1
      fm_scan_until(box, dispatcher) { fm_resolved?(store, orig) }.should be_true

      chain = store.attempt_runs(orig)
      chain.map(&.id).should eq([orig, "#{orig}:replay:1"])
      chain.all? { |run_row| %w[done failed].includes?(run_row.status) }.should be_true
      # 完成收口后：终局账本留痕、无活动恢复行（payload 清空不再可见）
      final_kinds = ::Sebas::Orchestration::Ledger.new(store).replay(orig).map(&.kind)
      final_kinds.should contain("recovery.resolved")
      store.run_recoveries(active_only: true).should be_empty
      store.close
    end

    it "主线⑥串联：预算耗尽转 needs_attention 通知恰一次，同因重发被去重" do
      store = fm_tmp_store
      flaky = FmFlakyTool.new(999)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      notifier = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger)
      wf = fm_workflow("fm-w6", [fm_action("probe", "fm.flaky")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 2, nil))
      engine, dispatcher, box = fm_setup(store, wf, registry, notifier: notifier)

      engine.run_sync(wf, "evt-w6").ok?.should be_false
      orig = "run:fm-w6:evt-w6"
      rid = fm_id(store, orig, "probe")

      box.now = FM_T0 + 31.seconds
      dispatcher.dispatch_due.should be >= 1
      fm_scan_until(box, dispatcher) { store.run_recovery(rid).try(&.state) == "needs_attention" }.should be_true
      flaky.call_count.should eq(2) # 谱系预算 2 次含原 Run，耗尽即止
      # §10：迁移通知恰一条账本（engine 内部会话无出站目标 → 仅留痕不投递，
      # deliver 闭包不触发——口径与 recovery_notifier_spec 同源）。
      notify_count = ledger.replay(orig).count(&.kind.==("recovery.notify"))
      notify_count.should eq(1)
      na_entry = ledger.replay(orig).find!(&.kind.==("recovery.needs_attention"))
      na_body = ::JSON.parse(na_entry.payload)
      na_body["reason"].as_s.should eq("budget_exhausted")

      # 预算耗尽态不进到期扫描：时间推移不再派发、不再通知。
      box.now = FM_T0 + 2.hours
      dispatcher.dispatch_due.should eq(0)
      flaky.call_count.should eq(2)
      ledger.replay(orig).count(&.kind.==("recovery.notify")).should eq(1)

      # 同因重发（同一目标同一原因）被去重，账本不落第二条。
      notifier.notify(orig, rid, "budget_exhausted", "budget out", nil, box.now).should be_false
      ledger.replay(orig).count(&.kind.==("recovery.notify")).should eq(1)
      store.close
    end

    it "主线⑦：needs_attention 用户 retry 派发走同一工具面，谱系续原 Run" do
      store = fm_tmp_store
      flaky = FmFlakyTool.new(999)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = fm_workflow("fm-w7", [fm_action("probe", "fm.flaky")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 2, nil))
      engine, dispatcher, box = fm_setup(store, wf, registry)
      writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, dispatcher,
        ::Sebas::Orchestration::Ledger.new(store))

      engine.run_sync(wf, "evt-w7").ok?.should be_false
      orig = "run:fm-w7:evt-w7"
      rid = fm_id(store, orig, "probe")
      box.now = FM_T0 + 31.seconds
      dispatcher.dispatch_due.should be >= 1
      fm_scan_until(box, dispatcher) { store.run_recovery(rid).try(&.state) == "needs_attention" }.should be_true
      flaky.call_count.should eq(2)

      # 用户权威重试：预算外显式派发一次 Attempt（同 registry，未新增工具）。
      writer.retry(rid, "operator").ok?.should be_true
      fm_wait_until { flaky.call_count == 3 }.should be_true
      store.attempt_runs(orig).map(&.id).should eq([orig, "#{orig}:replay:1", "#{orig}:replay:2"])
      store.close
    end

    it "§14 脱敏钉子：通知载荷闭集键、replan prompt 不含动作参数原文" do
      store = fm_tmp_store
      cred = FmCredTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(cred)
      secret_args = %({"password": "sup3rsecret", "account": "a@x"})
      wf = fm_workflow("fm-w8", [fm_action("probe", "fm.cred", "safe", "", secret_args)])
      provider = FmPromptProvider.new(%({"explanation": "auth failed; retry probe", "actions": [{"tool": "probe", "args": {}, "replay": "safe"}]}))
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      engine, dispatcher, box = fm_setup(store, wf, registry, replan_provider: provider)

      engine.run_sync(wf, "evt-w8").ok?.should be_false
      orig = "run:fm-w8:evt-w8"
      rid = fm_id(store, orig, "probe")
      fm_wait_until { store.run_recovery(rid).try(&.state) == "waiting_user" }.should be_true

      # LLM 输入面：wait_user 裁决自动生成一次 + 直接调用一次，prompt 均只含
      # 错误码/工具元数据/预算，不含参数原文。
      row = store.run_recovery(rid).should_not be_nil
      dispatcher.generate_replan_suggestion(wf, orig, wf.actions[0], row.payload)
      provider.prompts.size.should be >= 1
      provider.prompts.each do |prompt|
        prompt.should contain("auth_401")
        prompt.should_not contain("sup3rsecret")
      end

      # 通知面：载荷键闭集 {reason, recovery_id, message}，message=原因词本身。
      notifier = ::Sebas::Orchestration::RecoveryNotifier.new(store, ledger)
      notifier.notify(orig, rid, "waiting_user", "waiting_user", nil, box.now).should be_true
      entry = ledger.replay(orig).find(&.kind.==("recovery.notify")).should_not be_nil
      body = ::JSON.parse(entry.payload)
      body.as_h.keys.sort!.should eq(["message", "reason", "recovery_id"])
      body["message"].as_s.should_not contain("sup3rsecret")
      ledger.replay(orig).find(&.kind.==("recovery.replan")).should_not be_nil
      store.close
    end

    it "deadline_seconds 传播：失败 payload.deadline_at = 失败时刻 + 秒数（#834）" do
      store = fm_tmp_store
      flaky = FmFlakyTool.new(1)
      registry = ::Sebas::Tools::Registry.new
      registry.register(flaky)
      wf = fm_workflow("fm-w9", [fm_action("probe", "fm.flaky")],
        ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, 3, 7200))
      engine, _dispatcher, _box = fm_setup(store, wf, registry)

      engine.run_sync(wf, "evt-w9").ok?.should be_false
      orig = "run:fm-w9:evt-w9"
      rid = fm_id(store, orig, "probe")
      row = store.run_recovery(rid).should_not be_nil
      row.payload.deadline_at.should eq((FM_T0 + 7200.seconds).to_rfc3339)
      row.payload.failed_at.should eq(FM_T0.to_rfc3339)
      store.close
    end
  end
end
