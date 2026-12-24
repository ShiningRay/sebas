require "../support/report_delivery_spec_helper"

module Sebas
  describe "workflow report engine terminal integration (M11.4-WP2)" do
    it "engine done and stopped paths emit receipts without changing task status" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      registry = Tools.default_registry(channels)
      registry.register(ReportSpecTool.new)
      executor = Tools::Executor.new(registry, channels)
      ledger = Orchestration::Ledger.new(store)
      engine = Orchestration::Engine.new(store, executor, ledger: ledger)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      report_spec_wire(engine, delivery)
      done_wf = report_spec_workflow("wf-done", ["done"], "status=${run.status}", [report_spec_action])
      done_id = "run:wf-done:evt-done"
      engine.run_sync(done_wf, "evt-done").ok?.should be_true
      store.task_status?(done_id).should eq("done")
      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("status=done")
      report_spec_kinds(store, done_id).should eq(
        ["run.start", "action.start", "action.done", "run.done", "report.requested", "report.sent"])

      stopped_wf = report_spec_workflow("wf-stop", ["stopped"], "status=${run.status}", [report_spec_action])
      stopped_id = "run:wf-stop:evt-stop"
      engine.cancellations.request(stopped_id).should be_true
      engine.run_sync(stopped_wf, "evt-stop").ok?.should be_false
      store.task_status?(stopped_id).should eq("stopped")
      adapter.sends.size.should eq(2)
      adapter.sends.last[1].should eq("status=stopped")
      report_spec_kinds(store, stopped_id).should eq(
        ["run.start", "run.cancelled", "report.requested", "report.sent"])
      store.close
    end

    it "engine failed path renders action/error and keeps failed task terminal" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      registry = Tools.default_registry(channels)
      probe = ReportSpecTool.new("report.action", Tools::ToolResult.fail("send exploded", "smtp_down", Tools::ErrorCategory::Permanent))
      registry.register(probe)
      executor = Tools::Executor.new(registry, channels)
      ledger = Orchestration::Ledger.new(store)
      engine = Orchestration::Engine.new(store, executor, ledger: ledger)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      report_spec_wire(engine, delivery)
      workflow = report_spec_workflow(
        "wf-fail", ["failed"], "status=${run.status} action=${run.failed_action} error=${run.error}", [report_spec_action])
      run_id = "run:wf-fail:evt-fail"

      engine.run_sync(workflow, "evt-fail").ok?.should be_false
      store.task_status?(run_id).should eq("failed")
      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("status=failed action=send-step error=send exploded")
      report_spec_kinds(store, run_id).should eq(
        ["run.start", "action.start", "action.failed", "report.requested", "report.sent"])

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "send exploded")
      adapter.sends.size.should eq(1)
      store.close
    end

    it "engine refused-retry and lost-claim paths emit failed receipts" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      ledger = Orchestration::Ledger.new(store)
      engine = Orchestration::Engine.new(store, executor, ledger: ledger)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      report_spec_wire(engine, delivery)

      refused_wf = report_spec_workflow(
        "wf-refused", ["failed"], "status=${run.status} action=${run.failed_action} error=${run.error}",
        [report_spec_action])
      refused_id = "run:wf-refused:evt-refused"
      store.memo_insert?("action:#{refused_id}:send-step", "failed:previous").should be_true
      engine.run_sync(refused_wf, "evt-refused").ok?.should be_false
      store.task_status?(refused_id).should eq("failed")
      adapter.sends.last[1].should eq(
        "status=failed action=send-step error=action send-step previously failed (memo kept); recovery refuses retry")
      report_spec_kinds(store, refused_id).should contain("action.retry_refused")
      report_spec_kinds(store, refused_id).should contain("report.sent")

      claim_wf = report_spec_workflow(
        "wf-claim", ["failed"], "status=${run.status} action=${run.failed_action} error=${run.error}",
        [report_spec_action])
      claim_id = "run:wf-claim:evt-claim"
      store.memo_insert?("action:#{claim_id}:send-step", "running").should be_true
      engine.run_sync(claim_wf, "evt-claim").ok?.should be_false
      store.task_status?(claim_id).should eq("failed")
      adapter.sends.last[1].should eq(
        "status=failed action=send-step error=action send-step execution claim not acquired (interrupted residue or concurrent owner); outcome_unknown")
      report_spec_kinds(store, claim_id).should contain("action.outcome_unknown")
      report_spec_kinds(store, claim_id).should contain("report.sent")
      adapter.sends.size.should eq(2)
      store.close
    end

    it "emits one failed receipt when recover! hits restart limit" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      ledger = Orchestration::Ledger.new(store)
      engine = Orchestration::Engine.new(store, executor, ledger: ledger)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      report_spec_wire(engine, delivery)
      workflow = report_spec_workflow("wf-crash", ["failed"], "status=${run.status} error=${run.error}")
      engine.register(workflow)
      run_id = "run:wf-crash:evt-crash"
      store.create_task(run_id, "run", payload: %({"workflow":"wf-crash","session":"agent:main:engine:orchestration"}))
      resumed = store.recover!
      resumed.size.should eq(1)
      4.times do
        resumed.each { |task| store.resume_task(task.id) }
        resumed = store.recover!
      end
      store.task(run_id).status.should eq("failed")

      engine.resume_interrupted.should eq(0)
      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("status=failed error=restart limit exceeded")
      report_spec_kinds(store, run_id).should eq(
        ["run.restart_limit_exhausted", "report.requested", "report.sent"])

      engine.resume_interrupted.should eq(0)
      adapter.sends.size.should eq(1)
      store.close
    end
  end
end
