require "spec"
require "json"
require "../../src/orchestration/report_delivery"
require "../../src/orchestration/engine"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"
require "../../src/orchestration/fork/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 回执专用适配器：记录实际出站正文/幂等键，可注入一次失败。
class ReportSpecAdapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of Tuple(String, String, String?)
  property? fail_next : Bool = false

  def initialize(channel : String = "email", account : String = "report-acc")
    super(channel, account)
  end

  def start : Nil; end

  def stop : Nil; end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    return ::Sebas::Channels::SendResult.error("smtp unavailable") if @fail_next
    @sends << {peer, content, idempotency_key}
    ::Sebas::Channels::SendResult.success("report-msg-#{@sends.size}")
  end
end

# 固定结果工具：用于 engine 动作失败与结构化错误码验证。
class ReportSpecTool < ::Sebas::Tools::Tool
  getter calls = [] of JSON::Any

  def initialize(@name : String = "report.action", @result : ::Sebas::Tools::ToolResult = ::Sebas::Tools::ToolResult.success("ok"))
    super(@name, "report delivery probe", ::Sebas::Tools::ReplaySemantics::Effectful, ::Sebas::Tools::Risk::Medium)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls << args
    @result
  end
end

class ReportSpecRewriteDispatch < ::Sebas::Plugins::Dispatch
  def initialize(@replacement : String)
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub-interpreter"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    rewritten = payload.as_h.dup
    rewritten["content"] = JSON::Any.new(@replacement)
    ::Sebas::Plugins::CallOutcome.success(JSON::Any.new(rewritten), 0)
  end
end

class ReportSpecDenyDispatch < ::Sebas::Plugins::Dispatch
  def initialize
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub-interpreter"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    ::Sebas::Plugins::CallOutcome.error("hook_deny", "report blocked by policy", 0)
  end
end

def report_spec_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-report-delivery-spec", Random::Secure.hex(6)]
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def report_spec_action(id : String = "send-step", tool : String = "report.action") : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, tool, "{}", "effectful", "", "deny", 0)
end

def report_spec_workflow(id : String = "wf-report",
                         on : Array(String) = ["done", "failed", "stopped"],
                         template : String = "status=${run.status}",
                         actions : Array(::Sebas::Orchestration::DSL::Action) = [] of ::Sebas::Orchestration::DSL::Action) : ::Sebas::Orchestration::DSL::Workflow
  policy = ::Sebas::Orchestration::DSL::ReportPolicy.new(
    on, "email", "report-acc", "ops@example.com", template)
  ::Sebas::Orchestration::DSL::Workflow.new(
    id, "report delivery spec", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    actions, nil, nil, nil, nil, policy)
end

def report_spec_wire(engine : ::Sebas::Orchestration::Engine,
                     delivery : ::Sebas::Orchestration::ReportDelivery) : Nil
  engine.on_run_terminal = ->(workflow : ::Sebas::Orchestration::DSL::Workflow, run_id : String, ctx_session : String, status : String, failed_action : String?, error : String?) do
    delivery.on_run_terminal(workflow, run_id, ctx_session, status, failed_action, error)
    nil
  end
end

def report_spec_kinds(store : ::Sebas::Platform::Store::Store, run_id : String) : Array(String)
  store.ledger_replay(run_id).map(&.kind)
end

def report_spec_payload(store : ::Sebas::Platform::Store::Store, run_id : String, kind : String) : JSON::Any
  row = store.ledger_replay(run_id).find! { |item| item.kind == kind }
  JSON.parse(row.payload.to_s)
end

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
