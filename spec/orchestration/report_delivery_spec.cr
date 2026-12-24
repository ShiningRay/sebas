require "../support/report_delivery_spec_helper"

module Sebas
  describe "workflow report renderer and delivery (M11.4-WP2)" do
    it "renders the seven variables, truncates error, and preserves unknown placeholders" do
      template = "wf=${workflow.id};run=${run.id};status=${run.status};action=${run.failed_action};" \
                 "error=${run.error};evt=${trigger.event_id};src=${trigger.source};unknown=${trigger.nope}"
      error = "E" * 600
      rendered = Orchestration::ReportRenderer.render(
        template, "wf-1", "run:wf-1:evt-1", "failed", "evt-1", "hooks/wf-1", "send-step", error)
      rendered.should contain("wf=wf-1;run=run:wf-1:evt-1;status=failed;action=send-step;")
      rendered.should contain("error=#{"E" * 500};evt=evt-1;src=hooks/wf-1;unknown=${trigger.nope}")
      rendered.should_not contain("E" * 501)

      done = Orchestration::ReportRenderer.render(
        template, "wf-1", "run:wf-1:evt-2", "done", "evt-2", "hooks/wf-1", "send-step", "stale error")
      done.should contain("status=done;action=;error=;")
    end

    it "sends a done receipt with declared variables and ledger payloads without content" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      ledger = Orchestration::Ledger.new(store)
      delivery = Orchestration::ReportDelivery.new(store, executor, ledger)
      workflow = report_spec_workflow(template: "wf=${workflow.id} status=${run.status} action=${run.failed_action} error=${run.error}")
      run_id = "run:wf-report:evt-42"

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "done", "stale", "stale")

      adapter.sends.size.should eq(1)
      peer, content, adapter_key = adapter.sends.first
      peer.should eq("ops@example.com")
      content.should eq("wf=wf-report status=done action= error=")
      adapter_key.should eq("tool-send:report:evt-42:done")
      report_spec_kinds(store, run_id).should eq(["report.requested", "report.sent"])
      requested = report_spec_payload(store, run_id, "report.requested")
      requested["status"].as_s.should eq("done")
      requested["idempotency_key"].as_s.should eq("report:evt-42:done")
      requested["channel"].as_s.should eq("email")
      requested["account"].as_s.should eq("report-acc")
      requested.as_h.keys.sort!.should eq(["account", "channel", "idempotency_key", "status"])
      requested["content"]?.should be_nil
      requested["peer"]?.should be_nil
      report_spec_payload(store, run_id, "report.sent").should eq(requested)

      replay_id = "#{run_id}:replay:1"
      delivery.on_run_terminal(workflow, replay_id, "agent:main:engine:orchestration", "done")
      adapter.sends.size.should eq(1)
      report_spec_kinds(store, replay_id).should eq(["report.requested", "report.sent"])
      store.close
    end

    it "filters by policy status and defaults to failed/stopped" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      delivery = Orchestration::ReportDelivery.new(store, executor, Orchestration::Ledger.new(store))
      policy = Orchestration::DSL::ReportPolicy.new(
        channel: "email", account: "report-acc", peer: "ops@example.com", template: "${run.status}")
      workflow = Orchestration::DSL::Workflow.new(
        "wf-default", "default report", true,
        Orchestration::DSL::Trigger.new("webhook", "", "hooks/wf-default"),
        [] of Orchestration::DSL::Action, nil, nil, nil, nil, policy)
      done_id = "run:wf-default:evt-done"
      failed_id = "run:wf-default:evt-failed"

      delivery.on_run_terminal(workflow, done_id, "agent:main:engine:orchestration", "done")
      adapter.sends.size.should eq(0)
      store.ledger_replay(done_id).should be_empty

      delivery.on_run_terminal(workflow, failed_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")
      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("failed")
      report_spec_kinds(store, failed_id).should eq(["report.requested", "report.sent"])
      store.close
    end

    it "records structured send failure and does not retry after requested-only or evaluated window" do
      store = report_spec_store
      probe = ReportSpecTool.new("message.send", Tools::ToolResult.fail("smtp down", "smtp_down", Tools::ErrorCategory::Transient))
      registry = Tools::Registry.new
      registry.register(probe)
      channels = Channels::Registry.new
      executor = Tools::Executor.new(registry, channels)
      delivery = Orchestration::ReportDelivery.new(store, executor, Orchestration::Ledger.new(store))
      workflow = report_spec_workflow
      run_id = "run:wf-report:evt-fail"

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")
      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")

      probe.calls.size.should eq(1)
      report_spec_kinds(store, run_id).should eq(["report.requested", "report.failed"])
      failed = report_spec_payload(store, run_id, "report.failed")
      failed["error_code"].as_s.should eq("smtp_down")
      failed["status"].as_s.should eq("failed")
      failed["idempotency_key"].as_s.should eq("report:evt-fail:failed")
      failed["content"]?.should be_nil

      requested_only = "run:wf-report:evt-requested-only"
      store.ledger_append(requested_only, "report.requested", %({"status":"failed"}))
      delivery.on_run_terminal(workflow, requested_only, "agent:main:engine:orchestration", "failed", "send-step", "boom")
      probe.calls.size.should eq(1)
      report_spec_kinds(store, requested_only).should eq(["report.requested"])
      store.close
    end

    it "records no_adapter without changing run or recovery state" do
      store = report_spec_store
      channels = Channels::Registry.new
      executor = Tools::Executor.new(Tools.default_registry(channels), channels)
      delivery = Orchestration::ReportDelivery.new(store, executor, Orchestration::Ledger.new(store))
      workflow = report_spec_workflow("wf-no-adapter", ["failed"])
      run_id = "run:wf-no-adapter:evt-missing"
      store.create_task(run_id, "run", payload: %({"workflow":"wf-no-adapter"}))
      store.fail_task(run_id, "action failed")

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")

      store.task(run_id).status.should eq("failed")
      store.run_recoveries(false).should be_empty
      report_spec_kinds(store, run_id).should eq(["report.requested", "report.failed"])
      report_spec_payload(store, run_id, "report.failed")["error_code"].as_s.should eq("no_adapter")
      store.close
    end

    it "passes a receipt through message.sending rewrite before adapter delivery" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      registry = Tools.default_registry(channels)
      dispatcher = Plugins::HookDispatcher.new
      dispatcher.subscribe("message.sending", Plugins::Manifest.parse(
        %({"schema_version":1,"id":"report-rewriter","version":"1.0.0","api_version":"1","hooks":["message.sending"],"capabilities":["hooks.sensitive"]})))
      dispatcher.dispatch = ReportSpecRewriteDispatch.new("rewritten report")
      registry.find("message.send").as(Tools::MessageSendTool).hook_bus = Plugins::HookBus.new(dispatcher)
      executor = Tools::Executor.new(registry, channels)
      delivery = Orchestration::ReportDelivery.new(store, executor, Orchestration::Ledger.new(store))
      workflow = report_spec_workflow(template: "original report")
      run_id = "run:wf-report:evt-hook-rewrite"

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "done")

      adapter.sends.size.should eq(1)
      adapter.sends.first[1].should eq("rewritten report")
      report_spec_kinds(store, run_id).should eq(["report.requested", "report.sent"])
      store.close
    end

    it "records hook denial as report.failed and never retries" do
      store = report_spec_store
      adapter = ReportSpecAdapter.new
      channels = Channels::Registry.new
      channels.register(adapter)
      registry = Tools.default_registry(channels)
      dispatcher = Plugins::HookDispatcher.new
      dispatcher.subscribe("message.sending", Plugins::Manifest.parse(
        %({"schema_version":1,"id":"report-gate","version":"1.0.0","api_version":"1","hooks":["message.sending"],"capabilities":["hooks.sensitive"]})))
      dispatcher.dispatch = ReportSpecDenyDispatch.new
      registry.find("message.send").as(Tools::MessageSendTool).hook_bus = Plugins::HookBus.new(dispatcher)
      executor = Tools::Executor.new(registry, channels)
      delivery = Orchestration::ReportDelivery.new(store, executor, Orchestration::Ledger.new(store))
      workflow = report_spec_workflow
      run_id = "run:wf-report:evt-hook-deny"

      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")
      delivery.on_run_terminal(workflow, run_id, "agent:main:engine:orchestration", "failed", "send-step", "boom")

      adapter.sends.size.should eq(0)
      report_spec_kinds(store, run_id).should eq(["report.requested", "report.failed"])
      report_spec_payload(store, run_id, "report.failed")["error_code"].as_s.should eq("interrupted")
      store.close
    end
  end
end
