require "./spec_helper"
require "../../src/sebas"

# 恢复收口回执 spec（M11.4-WP3 #966）：活动恢复记录暂缓、Attempt done 收口
# 回执、#832 用户处置终态（skip/cancel）收口映射、手工 replay 同谱系、
# 幂等与故障注入（收口强杀 / 投递失败 / requested-only 丢失窗口）。
# 时钟/抖动全注入——无真实退避等待；助手自含（Rc/rc_ 前缀），不跨文件依赖。

class RrcFlakyTool < ::Sebas::Tools::Tool
  @calls = 0
  @mutex = Mutex.new

  def initialize(@fail_times : Int32 = 1,
                 @category : ::Sebas::Tools::ErrorCategory = ::Sebas::Tools::ErrorCategory::Transient,
                 @label : String = "rc boom")
    super("rrc.flaky", "rc flaky probe", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    n = @mutex.synchronize do
      @calls += 1
      @calls
    end
    return ::Sebas::Tools::ToolResult.success("ok-#{n}") if n > @fail_times
    ::Sebas::Tools::ToolResult.fail("#{@label} #{n}", "rc_error", @category)
  end

  def call_count : Int32
    @mutex.synchronize { @calls }
  end
end

RRC_T0 = ::Time.utc(2026, 12, 24, 6, 0, 0)

class RrcTimeBox
  property now : ::Time

  def initialize(@now)
  end
end

record RrcHarness,
  engine : ::Sebas::Orchestration::Engine,
  dispatcher : ::Sebas::Orchestration::RecoveryDispatcher,
  delivery : ::Sebas::Orchestration::ReportDelivery,
  adapter : ReportSpecAdapter,
  box : RrcTimeBox,
  writer : ::Sebas::Admin::Service::RecoveryWriteService

def rrc_action(id : String = "probe", tool : String = "rrc.flaky") : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, tool, "{}", "safe", "", "", 300)
end

def rrc_workflow(id : String = "wf-rc",
                 actions : Array(::Sebas::Orchestration::DSL::Action) = [rrc_action],
                 on : Array(String) = ["done", "failed", "stopped"],
                 template : String = "status=${run.status} action=${run.failed_action} error=${run.error} run=${run.id}",
                 max_attempts : Int32? = nil) : ::Sebas::Orchestration::DSL::Workflow
  recovery = max_attempts ? ::Sebas::Orchestration::DSL::RecoveryPolicy.new(true, max_attempts) : nil
  policy = ::Sebas::Orchestration::DSL::ReportPolicy.new(
    on, "email", "report-acc", "ops@example.com", template)
  ::Sebas::Orchestration::DSL::Workflow.new(
    id, "report recovery closure spec", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    actions, nil, nil, recovery, nil, policy)
end

def rrc_payload(run_id : String, action_id : String = "probe") : ::Sebas::Platform::Store::RunRecoveryPayload
  ::Sebas::Platform::Store::RunRecoveryPayload.new(
    original_run_id: run_id, action_id: action_id, tool: "rrc.flaky",
    replay: "safe", idempotent: false, checkpoint: nil,
    error_code: "rc_error", error_category: "transient", attempts: 1,
    deadline_at: nil, failed_at: RRC_T0.to_rfc3339)
end

def rrc_harness(store : ::Sebas::Platform::Store::Store,
                wf : ::Sebas::Orchestration::DSL::Workflow,
                flaky : RrcFlakyTool? = nil) : RrcHarness
  adapter = ReportSpecAdapter.new
  channels = ::Sebas::Channels::Registry.new
  channels.register(adapter)
  registry = ::Sebas::Tools.default_registry(channels)
  registry.register(flaky) if flaky
  executor = ::Sebas::Tools::Executor.new(registry, channels)
  ledger = ::Sebas::Orchestration::Ledger.new(store)
  engine = ::Sebas::Orchestration::Engine.new(store, executor, ledger: ledger)
  engine.register(wf)
  box = RrcTimeBox.new(RRC_T0)
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine, ledger,
    clock: -> { box.now }, jitter: -> { 0.0 })
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, a : ::Sebas::Orchestration::DSL::Action, r : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, a, r)
    nil
  end
  delivery = ::Sebas::Orchestration::ReportDelivery.new(store, executor, ledger)
  engine.on_run_terminal = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, session : String, status : String, fa : String?, err : String?) do
    delivery.on_run_terminal(w, run_id, session, status, fa, err)
    nil
  end
  writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, dispatcher, ledger)
  RrcHarness.new(engine, dispatcher, delivery, adapter, box, writer)
end

def rrc_wait_until(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

def rrc_wait_terminal(store, run_id : String, seconds : Time::Span = 5.seconds) : Bool
  rrc_wait_until(seconds) { %w[done failed stopped].includes?(store.task_status?(run_id).to_s) }
end

def rrc_report_kinds(store, run_id : String) : Array(String)
  store.ledger_replay(run_id).map(&.kind).select(&.starts_with?("report."))
end

module Sebas
  describe "恢复收口回执（M11.4-WP3 #966）" do
    it "E3(active)：五种活动恢复状态均暂缓回执，原 Run 与 Attempt 都按原 Run 判定" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      ledger = Orchestration::Ledger.new(store)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      wf = rrc_workflow("wf-defer", [] of Orchestration::DSL::Action, on: ["failed"])
      now = RRC_T0
      wall = now.to_rfc3339
      due = (now + 30.seconds).to_rfc3339

      store.create_run_recovery(rrc_payload("run:wf-defer:evt-rw"), due).should eq(:created)
      store.create_run_recovery_stateful(rrc_payload("run:wf-defer:evt-wu"), "waiting_user", nil, wall)
        .should eq(:created)
      store.create_run_recovery_stateful(rrc_payload("run:wf-defer:evt-rc"), "reconciling", due, wall)
        .should eq(:created)
      store.create_run_recovery_stateful(rrc_payload("run:wf-defer:evt-na"), "needs_attention", nil, wall)
        .should eq(:created)
      store.create_run_recovery(rrc_payload("run:wf-defer:evt-cl"), now.to_rfc3339).should eq(:created)
      claimed_id, _ = store.run_recovery_identity("run:wf-defer:evt-cl", "probe")
      store.claim_run_recovery(claimed_id, "w1", Time::Span.new(seconds: 60), now).should be_true

      %w[evt-rw evt-wu evt-rc evt-na evt-cl].each do |evt|
        orig = "run:wf-defer:#{evt}"
        delivery.on_run_terminal(wf, orig, "agent:main:engine:orchestration", "failed", "probe", "boom")
        delivery.on_run_terminal(wf, "#{orig}:replay:1", "agent:main:engine:orchestration", "failed", "probe", "boom")
        rrc_report_kinds(store, orig).should be_empty
        rrc_report_kinds(store, "#{orig}:replay:1").should be_empty
      end
      adapter.sends.size.should eq(0)

      # 终态后不再暂缓（skipped 由用户处置写出；其余原 Run 不受影响）
      skipped_id, _ = store.run_recovery_identity("run:wf-defer:evt-rw", "probe")
      store.transition_run_recovery(skipped_id, "retry_wait", "skipped").should be_true
      delivery.on_run_terminal(wf, "run:wf-defer:evt-rw", "agent:main:engine:orchestration",
        "failed", "probe", "boom")
      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("status=failed action=probe error=boom run=run:wf-defer:evt-rw")
      store.close
    end

    it "E4：活动恢复记录存在时原 Run 与各 Attempt 的 failed 均不出站；Attempt done 收口恰一封 done" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(2)
      wf = rrc_workflow("wf-e4", [rrc_action], on: ["done", "failed"],
        template: "status=${run.status} run=${run.id} action=${run.failed_action} error=${run.error}")
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e4:evt-e4"
      rid = store.run_recovery_identity(orig, "probe")[0]

      h.engine.run_sync(wf, "evt-e4").ok?.should be_false
      store.task_status?(orig).should eq("failed")
      store.run_recovery(rid).try(&.state).should eq("retry_wait")
      h.adapter.sends.size.should eq(0)
      rrc_report_kinds(store, orig).should be_empty

      h.box.now = RRC_T0 + 31.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt1 = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt1).should be_true
      rrc_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }.should be_true
      store.task_status?(attempt1).should eq("failed")
      h.adapter.sends.size.should eq(0)
      rrc_report_kinds(store, attempt1).should be_empty

      h.box.now = RRC_T0 + 62.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt2 = "#{orig}:replay:2"
      rrc_wait_terminal(store, attempt2).should be_true
      store.task_status?(attempt2).should eq("done")
      h.adapter.sends.size.should eq(0) # Attempt done 终态暂缓，留待收口

      h.box.now = RRC_T0 + 93.seconds
      h.dispatcher.dispatch_due.should eq(1)
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[1].should eq("status=done run=#{attempt2} action= error=")
      h.adapter.sends.first[2].should eq("tool-send:report:evt-e4:done")
      rrc_report_kinds(store, orig).should be_empty
      rrc_report_kinds(store, attempt1).should be_empty
      rrc_report_kinds(store, attempt2).should eq(["report.requested", "report.sent"])
      store.run_recovery(rid).should be_nil
      store.run_recoveries(false).should be_empty

      # 收口后再扫不重发
      h.box.now = RRC_T0 + 200.seconds
      h.dispatcher.dispatch_due.should eq(0)
      h.adapter.sends.size.should eq(1)
      store.close
    end

    it "E5：needs_attention 期间无回执；skip 收口按最近 failed Run 发 failed（payload action_id + tasks.result）" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(99)
      wf = rrc_workflow("wf-e5", [rrc_action], on: ["done", "failed", "stopped"], max_attempts: 2)
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e5:evt-e5"
      rid = store.run_recovery_identity(orig, "probe")[0]

      h.engine.run_sync(wf, "evt-e5").ok?.should be_false
      store.run_recovery(rid).try(&.state).should eq("retry_wait")
      h.adapter.sends.size.should eq(0)

      h.box.now = RRC_T0 + 31.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt).should be_true
      rrc_wait_until { store.run_recovery(rid).try(&.payload.attempts) == 2 }.should be_true
      h.adapter.sends.size.should eq(0)

      h.box.now = RRC_T0 + 62.seconds
      h.dispatcher.dispatch_due.should eq(1) # 谱系=2 ≥ 预算 → needs_attention
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("needs_attention")
      h.adapter.sends.size.should eq(0)
      h.dispatcher.dispatch_due.should eq(0) # needs_attention 无自动唤醒

      result = h.writer.skip(rid, "operator-1")
      result.ok?.should be_true
      store.run_recovery(rid).try(&.state).should eq("skipped")
      failed_result = store.task_result(attempt) || ""
      failed_result.should_not be_empty
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[1].should eq(
        "status=failed action=probe error=#{failed_result} run=#{attempt}")
      h.adapter.sends.first[2].should eq("tool-send:report:evt-e5:failed")

      # 二次处置被拒，不重复回执
      h.writer.skip(rid, "operator-1").status.should eq(409)
      h.adapter.sends.size.should eq(1)
      store.close
    end

    it "E5：waiting_user 期间无回执；用户处置收口后恰一封 failed" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(99, Tools::ErrorCategory::NeedsUser, "need creds")
      wf = rrc_workflow("wf-e5-wu", [rrc_action], on: ["failed"])
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e5-wu:evt-wu"
      rid = store.run_recovery_identity(orig, "probe")[0]

      h.engine.run_sync(wf, "evt-wu").ok?.should be_false
      store.task_status?(orig).should eq("failed")
      store.run_recovery(rid).try(&.state).should eq("waiting_user")
      h.adapter.sends.size.should eq(0)
      rrc_report_kinds(store, orig).should be_empty
      h.dispatcher.dispatch_due.should eq(0)
      h.adapter.sends.size.should eq(0)

      h.writer.skip(rid, "operator-2").ok?.should be_true
      store.run_recovery(rid).try(&.state).should eq("skipped")
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[1].should eq(
        "status=failed action=probe error=#{store.task_result(orig)} run=#{orig}")
      store.close
    end

    it "E5：谱系最近 Run 为 stopped 时用户取消收口报 stopped；on 不含 stopped 则不出站" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(99)
      wf = rrc_workflow("wf-e5-stop", [rrc_action], on: ["failed", "stopped"], max_attempts: 1)
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e5-stop:evt-stop"
      rid = store.run_recovery_identity(orig, "probe")[0]
      h.engine.run_sync(wf, "evt-stop").ok?.should be_false
      store.run_recovery(rid).try(&.state).should eq("needs_attention")
      h.adapter.sends.size.should eq(0)

      stopped_attempt = "#{orig}:replay:1"
      store.create_task(stopped_attempt, "run", parent_id: orig,
        payload: %({"workflow":"wf-e5-stop","session":"agent:main:engine:orchestration"}))
      store.stop_task(stopped_attempt, %({"cancelled":true}))

      h.writer.cancel(rid, "operator-3").ok?.should be_true
      store.run_recovery(rid).try(&.state).should eq("superseded")
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[1].should eq(
        "status=stopped action= error= run=#{stopped_attempt}")
      h.adapter.sends.first[2].should eq("tool-send:report:evt-stop:stopped")

      # on 过滤：同场景 workflow 只声明 failed → stopped 不发
      wf_filtered = rrc_workflow("wf-e5-filter", [rrc_action], on: ["failed"], max_attempts: 1)
      h2 = rrc_harness(store, wf_filtered, flaky)
      orig2 = "run:wf-e5-filter:evt-filter"
      rid2 = store.run_recovery_identity(orig2, "probe")[0]
      h2.engine.run_sync(wf_filtered, "evt-filter").ok?.should be_false
      store.create_task("#{orig2}:replay:1", "run", parent_id: orig2)
      store.stop_task("#{orig2}:replay:1", %({"cancelled":true}))
      h2.writer.cancel(rid2, "operator-3").ok?.should be_true
      h2.adapter.sends.size.should eq(0)
      store.close
    end

    it "E7：手工 runs.replay 与自动恢复同谱系同判定，收口以原 trigger 幂等键单报" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(1)
      wf = rrc_workflow("wf-e7-manual", [rrc_action], on: ["done", "failed"])
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e7-manual:evt-manual"
      rid = store.run_recovery_identity(orig, "probe")[0]
      h.engine.run_sync(wf, "evt-manual").ok?.should be_false
      store.run_recovery(rid).try(&.state).should eq("retry_wait")
      h.adapter.sends.size.should eq(0)

      writer = Admin::Service::RunReplayWriter.new(store, h.engine,
        ->(task_id : String, event : String, payload : String) do
          Orchestration::Ledger.new(store).append(task_id, event, payload)
        end)
      replay = writer.replay(orig, "operator-4")
      replay.ok?.should be_true
      attempt = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt).should be_true
      store.task_status?(attempt).should eq("done")
      h.adapter.sends.size.should eq(0) # Attempt done 暂缓

      h.box.now = Time.utc + 2.minutes
      h.dispatcher.dispatch_due.should eq(1)
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[1].should eq("status=done action= error= run=#{attempt}")
      h.adapter.sends.first[2].should eq("tool-send:report:evt-manual:done")
      store.run_recovery(rid).should be_nil
      store.close
    end

    it "故障注入：收口落库前强杀不双发、落库后重扫不双发，且不阻塞收口" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(1)
      wf = rrc_workflow("wf-e7-crash", [rrc_action], on: ["done", "failed"])
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e7-crash:evt-crash"
      rid = store.run_recovery_identity(orig, "probe")[0]
      h.engine.run_sync(wf, "evt-crash").ok?.should be_false
      h.box.now = RRC_T0 + 31.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt).should be_true
      store.task_status?(attempt).should eq("done")
      h.adapter.sends.size.should eq(0) # 收口前无回执

      # 模拟收口落库前强杀：complete_run_recovery 的 done 更新被中止
      store.db.exec(
        "CREATE TRIGGER rc_abort_complete BEFORE UPDATE ON occurrences " \
        "WHEN NEW.state = 'done' BEGIN SELECT RAISE(ABORT, 'rc simulated crash'); END"
      )
      h.box.now = RRC_T0 + 62.seconds
      h.dispatcher.dispatch_due.should eq(0)
      h.adapter.sends.size.should eq(1) # 回执已发、收口未落库
      store.run_recovery(rid).try(&.state).should eq("claimed")

      # 回收过期租约后重扫：幂等屏障命中，不双发，收口补成功
      store.db.exec("DROP TRIGGER rc_abort_complete")
      h.box.now = RRC_T0 + 200.seconds
      h.dispatcher.dispatch_due.should eq(1)
      h.adapter.sends.size.should eq(1)
      store.run_recovery(rid).should be_nil
      rrc_report_kinds(store, attempt).count("report.requested").should eq(1)
      rrc_report_kinds(store, attempt).count("report.sent").should eq(1)

      # 落库后再扫：记录已 done 清 payload，不重发
      h.box.now = RRC_T0 + 400.seconds
      h.dispatcher.dispatch_due.should eq(0)
      h.adapter.sends.size.should eq(1)
      store.close
    end

    it "故障注入：收口前强杀（Attempt done 后未收口）重启重扫恰一封，投递失败不阻塞收口" do
      store = report_spec_store
      path = store.path
      flaky = RrcFlakyTool.new(1)
      wf = rrc_workflow("wf-e7-reopen", [rrc_action], on: ["done", "failed"])
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e7-reopen:evt-reopen"
      rid = store.run_recovery_identity(orig, "probe")[0]
      h.engine.run_sync(wf, "evt-reopen").ok?.should be_false
      h.box.now = RRC_T0 + 31.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt).should be_true
      store.task_status?(attempt).should eq("done")
      h.adapter.sends.size.should eq(0)
      store.close

      # 重启（新 Store/Engine/Dispatcher）：未收口记录仍在，重扫发恰一封
      reopened = Platform::Store::Store.new(path)
      channels = Channels::Registry.new
      channels.register(h.adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      engine2 = Orchestration::Engine.new(reopened, executor, ledger: Orchestration::Ledger.new(reopened))
      engine2.register(wf)
      box = RrcTimeBox.new(RRC_T0 + 62.seconds)
      dispatcher2 = Orchestration::RecoveryDispatcher.new(reopened, engine2,
        Orchestration::Ledger.new(reopened), clock: -> { box.now }, jitter: -> { 0.0 })
      dispatcher2.dispatch_due.should eq(1)
      h.adapter.sends.size.should eq(1)
      h.adapter.sends.first[2].should eq("tool-send:report:evt-reopen:done")
      reopened.run_recovery(rid).should be_nil

      # 投递失败：落 report.failed 但不阻塞收口
      store2 = report_spec_store
      wf_fail = rrc_workflow("wf-e7-deliver-fail", [rrc_action], on: ["done"])
      h2 = rrc_harness(store2, wf_fail, RrcFlakyTool.new(1))
      orig2 = "run:wf-e7-deliver-fail:evt-df"
      rid2 = store2.run_recovery_identity(orig2, "probe")[0]
      h2.engine.run_sync(wf_fail, "evt-df").ok?.should be_false
      h2.box.now = RRC_T0 + 31.seconds
      h2.dispatcher.dispatch_due.should eq(1)
      attempt2 = "#{orig2}:replay:1"
      rrc_wait_terminal(store2, attempt2).should be_true
      h2.adapter.fail_next = true
      h2.box.now = RRC_T0 + 62.seconds
      h2.dispatcher.dispatch_due.should eq(1)
      store2.run_recovery(rid2).should be_nil # 投递失败不阻塞收口
      store2.task_status?(attempt2).should eq("done")
      rrc_report_kinds(store2, attempt2).should eq(["report.requested", "report.failed"])
      store2.ledger_replay(orig2).map(&.kind).should contain("recovery.resolved")
      reopened.close
      store2.close
    end

    it "故障注入：report.requested 之后强杀，无终事件可查且重扫不补发" do
      store = report_spec_store
      flaky = RrcFlakyTool.new(1)
      wf = rrc_workflow("wf-e7-requested", [rrc_action], on: ["done"])
      h = rrc_harness(store, wf, flaky)
      orig = "run:wf-e7-requested:evt-req"
      rid = store.run_recovery_identity(orig, "probe")[0]
      h.engine.run_sync(wf, "evt-req").ok?.should be_false
      h.box.now = RRC_T0 + 31.seconds
      h.dispatcher.dispatch_due.should eq(1)
      attempt = "#{orig}:replay:1"
      rrc_wait_terminal(store, attempt).should be_true

      # 模拟 report.requested 落库后、终事件前崩溃：report.sent/failed 写失败
      store.db.exec(
        "CREATE TRIGGER rc_abort_report_outcome BEFORE INSERT ON ledger " \
        "WHEN NEW.kind IN ('report.sent','report.failed') " \
        "BEGIN SELECT RAISE(ABORT, 'rc simulated crash'); END"
      )
      h.box.now = RRC_T0 + 62.seconds
      h.dispatcher.dispatch_due.should eq(1)
      h.adapter.sends.size.should eq(1)
      rrc_report_kinds(store, attempt).should eq(["report.requested"]) # 无终事件可查
      store.run_recovery(rid).should be_nil                            # 丢失窗口不阻塞收口

      store.db.exec("DROP TRIGGER rc_abort_report_outcome")
      h.box.now = RRC_T0 + 400.seconds
      h.dispatcher.dispatch_due.should eq(0)
      h.adapter.sends.size.should eq(1) # 不补发、不重试
      store.close
    end
  end
end
