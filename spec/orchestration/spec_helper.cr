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
