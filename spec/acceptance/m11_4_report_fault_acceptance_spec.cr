# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地回环运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "../support/m11_4_acceptance_support"

def m114_reopen(path : Path, adapter : M114Adapter,
                workflow : ::Sebas::Orchestration::DSL::Workflow,
                now : ::Time) : NamedTuple(
  store: ::Sebas::Platform::Store::Store,
  engine: ::Sebas::Orchestration::Engine,
  dispatcher: ::Sebas::Orchestration::RecoveryDispatcher,
  box: M114TimeBox,
  delivery: ::Sebas::Orchestration::ReportDelivery,
  ledger: ::Sebas::Orchestration::Ledger)
  store = ::Sebas::Platform::Store::Store.new(path)
  channels = ::Sebas::Channels::Registry.new
  channels.register(adapter)
  executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
  ledger = ::Sebas::Orchestration::Ledger.new(store)
  engine = ::Sebas::Orchestration::Engine.new(store, executor, ledger: ledger)
  engine.register(workflow)
  box = M114TimeBox.new(now)
  delivery = ::Sebas::Orchestration::ReportDelivery.new(store, executor, ledger)
  engine.on_run_terminal = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, session : String, status : String, fa : String?, err : String?) do
    delivery.on_run_terminal(w, run_id, session, status, fa, err)
    nil
  end
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine, ledger,
    clock: -> { box.now }, jitter: -> { 0.0 }, reports: delivery)
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, action : ::Sebas::Orchestration::DSL::Action, result : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, action, result)
    nil
  end
  {store: store, engine: engine, dispatcher: dispatcher, box: box, delivery: delivery, ledger: ledger}
end

module Sebas
  describe "M11.4 workflow 回执故障注入验收（#968，隔离实例）" do
    it "终态落库后回执前强杀：重启不补发、账本无 report.*（即时丢失窗口）" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("fault-terminal-kill", tool, with_delivery: false, with_recovery: false)
      adapter = M114Acc.unwrap(h.adapter)
      begin
        wf = M114Acc.workflow("wf-m114-fault-kill", on: ["done"], template: "status=${run.status}")
        h.engine.register(wf)
        run_id = "run:wf-m114-fault-kill:evt-kill"
        h.engine.run_sync(wf, "evt-kill").ok?.should be_true
        h.store.task_status?(run_id).should eq("done")
        h.store.ledger_replay(run_id).map(&.kind).should eq(
          ["run.start", "action.start", "action.done", "run.done"])
        adapter.sends.should be_empty
        path = h.dir / "sebas.db"
        h.store.close

        reopened = m114_reopen(path, adapter, wf, M114_T0 + 1.minute)
        begin
          reopened[:engine].resume_interrupted.should eq(0)
          sleep 50.milliseconds
          adapter.sends.should be_empty
          reopened[:store].task_status?(run_id).should eq("done")
          reopened[:store].ledger_replay(run_id).map(&.kind).should eq(
            ["run.start", "action.start", "action.done", "run.done"])
          M114Acc.report_kinds(reopened[:store], run_id).should be_empty
        ensure
          reopened[:store].close
        end
      ensure
        FileUtils.rm_rf(h.dir)
      end
    end

    it "report.requested 后强杀：无终事件可查、重扫不补发" do
      tool = M114ScriptTool.new
      h = M114Acc.harness("fault-requested-kill", tool)
      begin
        wf = M114Acc.workflow("wf-m114-fault-req", on: ["done"], template: "status=${run.status}")
        h.engine.register(wf)
        adapter = M114Acc.unwrap(h.adapter)
        run_id = "run:wf-m114-fault-req:evt-req"
        h.store.db.exec(
          "CREATE TRIGGER m114_abort_report_outcome BEFORE INSERT ON ledger " \
          "WHEN NEW.kind IN ('report.sent','report.failed') " \
          "BEGIN SELECT RAISE(ABORT, 'm114 simulated crash'); END"
        )
        h.engine.run_sync(wf, "evt-req").ok?.should be_true
        h.store.task_status?(run_id).should eq("done")
        adapter.sends.size.should eq(1)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested"])

        h.store.db.exec("DROP TRIGGER m114_abort_report_outcome")
        M114Acc.unwrap(h.delivery).on_run_terminal(
          wf, run_id, "agent:main:engine:orchestration", "done")
        adapter.sends.size.should eq(1)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested"])
      ensure
        M114Acc.close(h)
      end
    end

    it "收口落库前强杀：Attempt done 后未收口，重启重扫恰一封 done 并完成收口" do
      tool = M114ScriptTool.new(fail_times: 1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("fault-closure-before", tool)
      adapter = M114Acc.unwrap(h.adapter)
      begin
        wf = M114Acc.workflow("wf-m114-fault-closure", on: ["done", "failed"],
          template: "status=${run.status} run=${run.id}")
        h.engine.register(wf)
        orig = "run:wf-m114-fault-closure:evt-closure"
        h.engine.run_sync(wf, "evt-closure").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        h.box.now = M114_T0 + 31.seconds
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        attempt = "#{orig}:replay:1"
        M114Acc.wait_terminal(h.store, attempt).should be_true
        h.store.task_status?(attempt).should eq("done")
        adapter.sends.should be_empty
        path = h.dir / "sebas.db"
        h.store.close

        reopened = m114_reopen(path, adapter, wf, M114_T0 + 2.minutes)
        begin
          reopened[:dispatcher].dispatch_due.should eq(1)
          adapter.sends.size.should eq(1)
          adapter.sends.first[1].should eq("status=done run=#{attempt}")
          adapter.sends.first[2].should eq("tool-send:report:evt-closure:done")
          reopened[:store].run_recovery(rid).should be_nil
          reopened[:store].run_recoveries(false).should be_empty
          M114Acc.report_kinds(reopened[:store], attempt).should eq(["report.requested", "report.sent"])
          reopened[:box].now = M114_T0 + 10.minutes
          reopened[:dispatcher].dispatch_due.should eq(0)
          adapter.sends.size.should eq(1)
        ensure
          reopened[:store].close
        end
      ensure
        FileUtils.rm_rf(h.dir)
      end
    end

    it "收口落库前中止（trigger abort complete_run_recovery）与落库后重启：均不双发" do
      tool = M114ScriptTool.new(fail_times: 1, category: Tools::ErrorCategory::Transient)
      h = M114Acc.harness("fault-closure-abort", tool)
      adapter = M114Acc.unwrap(h.adapter)
      begin
        wf = M114Acc.workflow("wf-m114-fault-abort", on: ["done", "failed"],
          template: "status=${run.status} run=${run.id}")
        h.engine.register(wf)
        orig = "run:wf-m114-fault-abort:evt-abort"
        h.engine.run_sync(wf, "evt-abort").ok?.should be_false
        rid = M114Acc.unwrap(h.store.run_recoveries(false).first?).id
        h.box.now = M114_T0 + 31.seconds
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        attempt = "#{orig}:replay:1"
        M114Acc.wait_terminal(h.store, attempt).should be_true
        h.store.task_status?(attempt).should eq("done")
        adapter.sends.should be_empty

        h.store.db.exec(
          "CREATE TRIGGER m114_abort_complete BEFORE UPDATE ON occurrences " \
          "WHEN NEW.state = 'done' BEGIN SELECT RAISE(ABORT, 'm114 simulated crash'); END"
        )
        h.box.now = M114_T0 + 2.minutes
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(0)
        adapter.sends.size.should eq(1)
        h.store.run_recovery(rid).try(&.state).should eq("claimed")

        h.store.db.exec("DROP TRIGGER m114_abort_complete")
        h.box.now = M114_T0 + 10.minutes
        M114Acc.unwrap(h.dispatcher).dispatch_due.should eq(1)
        adapter.sends.size.should eq(1)
        h.store.run_recovery(rid).should be_nil
        M114Acc.report_kinds(h.store, attempt).count("report.requested").should eq(1)
        M114Acc.report_kinds(h.store, attempt).count("report.sent").should eq(1)

        path = h.dir / "sebas.db"
        h.store.close
        reopened = m114_reopen(path, adapter, wf, M114_T0 + 20.minutes)
        begin
          reopened[:dispatcher].dispatch_due.should eq(0)
          adapter.sends.size.should eq(1)
          reopened[:store].run_recovery(rid).should be_nil
          M114Acc.report_kinds(reopened[:store], attempt).count("report.sent").should eq(1)
        ensure
          reopened[:store].close
        end
      ensure
        FileUtils.rm_rf(h.dir)
      end
    end

    it "intent 未知态：不重发、report.failed 不改终态" do
      tool = M114ScriptTool.new(fail_times: -1)
      h = M114Acc.harness("fault-intent", tool)
      begin
        wf = M114Acc.workflow("wf-m114-fault-intent", on: ["failed"])
        h.engine.register(wf)
        run_id = "run:wf-m114-fault-intent:evt-intent"
        h.store.memo_put("tool-send:report:evt-intent:failed", "intent")
        h.engine.run_sync(wf, "evt-intent").ok?.should be_false
        h.store.task_status?(run_id).should eq("failed")
        adapter = M114Acc.unwrap(h.adapter)
        adapter.attempts.should eq(0)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.failed"])
        M114Acc.report_payload(h.store, run_id, "report.failed")["error_code"].as_s.should eq("interrupted")
        M114Acc.unwrap(h.delivery).on_run_terminal(
          wf, run_id, "agent:main:engine:orchestration", "failed", "a0", "m114 failure")
        adapter.attempts.should eq(0)
        M114Acc.report_kinds(h.store, run_id).should eq(["report.requested", "report.failed"])
      ensure
        M114Acc.close(h)
      end
    end
  end
end
