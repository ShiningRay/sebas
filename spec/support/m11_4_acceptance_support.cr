# frozen_string_literal: true

# M11.4 独立验收（#968）公共夹具：隔离临时目录、假渠道适配器、脚本化工具、
# 恢复派发器时钟盒与 Gateway 装载实例。仅在临时目录与本地回环运行，不访问外部网络。

require "file_utils"
require "json"
require "random/secure"
require "log/spec"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/orchestration/workflow_directory"
require "../../src/orchestration/reload/workflow_reloader"
require "../../src/admin/service/recovery_writer"
require "../../src/admin/service/run_replay_writer"
require "../../src/plugins/hook_bus"
require "../../src/plugins/hook_dispatcher"
require "../../src/plugins/manifest"
require "./gateway_spec_helper"

# Linux spec 二进制链接属性：同 M11.3/M11.7 验收夹具，取消默认 -rdynamic
# 导出，避免验收 spec 增长后 ld.so 版本表越界报 xmlFree 假性链接错误。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M114NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

# 假渠道适配器：记录成功出站与尝试次数，可脚本化发送失败。
class M114Adapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of Tuple(String, String, String?)
  getter attempts = 0
  property? fail_next = false

  def initialize(channel : String = "email", account : String = "report-acc")
    super(channel, account)
  end

  def start : Nil
  end

  def stop : Nil
  end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @attempts += 1
    return ::Sebas::Channels::SendResult.error("m114 smtp unavailable") if @fail_next
    @sends << {peer, content, idempotency_key}
    ::Sebas::Channels::SendResult.success("m114-msg-#{@sends.size}")
  end
end

# 脚本化动作工具：前 fail_times 次失败（可注入分类/长错误），之后成功。
class M114ScriptTool < ::Sebas::Tools::Tool
  getter calls = 0
  property error_message : String
  property category : ::Sebas::Tools::ErrorCategory?
  property fail_times : Int32

  def initialize(@name : String = "m114.action",
                 fail_times : Int32 = 0,
                 error_message : String = "m114 failure",
                 category : ::Sebas::Tools::ErrorCategory? = ::Sebas::Tools::ErrorCategory::Permanent)
    super(@name, "m114 scripted action", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
    @fail_times = fail_times
    @error_message = error_message
    @category = category
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls += 1
    if @fail_times < 0 || @calls <= @fail_times
      return ::Sebas::Tools::ToolResult.fail(@error_message, "m114_error", @category)
    end
    ::Sebas::Tools::ToolResult.success("ok")
  end
end

# 预检拒绝桩：以 message.send 名义注册，验证 E9 preflight 拒绝路径。
class M114PreflightSendTool < ::Sebas::Tools::Tool
  getter calls = 0

  def initialize
    super("message.send", "m114 preflight stub", ::Sebas::Tools::ReplaySemantics::Effectful,
      ::Sebas::Tools::Risk::High, ::Sebas::Tools::SideEffect::NetWrite)
  end

  def preflight(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : String?
    "m114 preflight blocked"
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls += 1
    ::Sebas::Tools::ToolResult.success("sent")
  end
end

class M114RewriteDispatch < ::Sebas::Plugins::Dispatch
  def initialize(@replacement : String)
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    rewritten = payload.as_h.dup
    rewritten["content"] = JSON::Any.new(@replacement)
    ::Sebas::Plugins::CallOutcome.success(JSON::Any.new(rewritten), 0)
  end
end

class M114DenyDispatch < ::Sebas::Plugins::Dispatch
  def initialize
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    ::Sebas::Plugins::CallOutcome.error("hook_deny", "m114 report blocked", 0)
  end
end

class M114RecordingDispatch < ::Sebas::Plugins::Dispatch
  getter hooks_seen = [] of String

  def initialize
    super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
    @hooks_seen << hook
    ::Sebas::Plugins::CallOutcome.success(nil, 0)
  end
end

class M114TimeBox
  property now : ::Time

  def initialize(@now : ::Time)
  end
end

record M114Harness,
  store : ::Sebas::Platform::Store::Store,
  engine : ::Sebas::Orchestration::Engine,
  executor : ::Sebas::Tools::Executor,
  channels : ::Sebas::Channels::Registry,
  registry : ::Sebas::Tools::Registry,
  adapter : M114Adapter?,
  ledger : ::Sebas::Orchestration::Ledger,
  delivery : ::Sebas::Orchestration::ReportDelivery?,
  dispatcher : ::Sebas::Orchestration::RecoveryDispatcher?,
  writer : ::Sebas::Admin::Service::RecoveryWriteService?,
  box : M114TimeBox,
  dir : Path

M114_T0 = ::Time.utc(2026, 12, 24, 6, 0, 0)

module M114Acc
  extend self

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M114NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m114-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.mkdir_p(dir)
    dir
  end

  def unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
    raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
    value
  end

  def config : ::Sebas::Platform::Config::Config
    yaml = gw_random_port_yaml + "\n" + <<-YAML
      channels:
        email:
          accounts:
            - id: test-acc
              platform: 127.0.0.1
              receive: imap-idle
              smtp: { port: 2525, tls: none }
              credentials: { user: me@example.com, password: p }
      agents:
        main:
          model: fake/main
          compaction:
            idle: { enabled: false }
            token: { enabled: false }
      bindings:
        - { channel: email, account: test-acc, peer: "*", agent: main }
      YAML
    ::Sebas::Platform::Config::Loader.from_content(yaml)
  end

  def gateway(config : ::Sebas::Platform::Config::Config, dir : Path) : ::Sebas::Platform::CLI::Gateway
    ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
      ::Sebas::Providers::FakeProvider.new(agent.model, ["ok"]).as(::Sebas::Providers::Provider)
    end
  end

  def with_gateway(tag : String, workflows : Hash(String, String),
                   &block : ::Sebas::Platform::CLI::Gateway, Path -> Nil) : Nil
    dir = tmp_dir(tag)
    FileUtils.mkdir_p(dir / "workflows")
    workflows.each { |id, yaml| File.write(dir / "workflows" / "#{id}.yaml", yaml) }
    previous = ::Sebas::Platform::Config::CURRENT.get
    gw = gateway(config, dir)
    begin
      block.call(gw, dir)
    ensure
      gw.shutdown
      ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
      FileUtils.rm_rf(dir)
    end
  end

  def harness(tag : String, tool : ::Sebas::Tools::Tool? = nil,
              with_adapter : Bool = true, with_recovery : Bool = true,
              with_delivery : Bool = true,
              custom_registry : ::Sebas::Tools::Registry? = nil,
              custom_channels : ::Sebas::Channels::Registry? = nil) : M114Harness
    dir = tmp_dir(tag)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    adapter = with_adapter ? M114Adapter.new : nil
    channels = custom_channels || ::Sebas::Channels::Registry.new
    if adapter && custom_channels.nil?
      channels.register(adapter)
    end
    registry = custom_registry || ::Sebas::Tools.default_registry(channels)
    registry.register(tool) if tool && custom_registry.nil?
    executor = ::Sebas::Tools::Executor.new(registry, channels)
    ledger = ::Sebas::Orchestration::Ledger.new(store)
    engine = ::Sebas::Orchestration::Engine.new(store, executor, ledger: ledger)
    box = M114TimeBox.new(M114_T0)
    delivery = with_delivery ? ::Sebas::Orchestration::ReportDelivery.new(store, executor, ledger) : nil
    dispatcher = nil.as(::Sebas::Orchestration::RecoveryDispatcher?)
    writer = nil.as(::Sebas::Admin::Service::RecoveryWriteService?)
    if with_recovery
      disp = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine, ledger,
        clock: -> { box.now }, jitter: -> { 0.0 }, reports: delivery)
      dispatcher = disp
      engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, action : ::Sebas::Orchestration::DSL::Action, result : ::Sebas::Tools::ToolResult) do
        disp.on_action_failed(w, run_id, action, result)
        nil
      end
      writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, disp, ledger)
    end
    if del = delivery
      engine.on_run_terminal = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, session : String, status : String, fa : String?, err : String?) do
        del.on_run_terminal(w, run_id, session, status, fa, err)
        nil
      end
    end
    M114Harness.new(store, engine, executor, channels, registry, adapter, ledger,
      delivery, dispatcher, writer, box, dir)
  end

  def close(h : M114Harness) : Nil
    h.store.close
    FileUtils.rm_rf(h.dir)
  end

  def workflow(id : String, tool_name : String = "m114.action", actions_count : Int32 = 1,
               on : Array(String)? = ["failed", "stopped"],
               template : String = "status=${run.status} action=${run.failed_action} error=${run.error} run=${run.id}",
               channel : String = "email", account : String = "report-acc",
               peer : String = "ops@example.com", report : Bool = true,
               recovery : ::Sebas::Orchestration::DSL::RecoveryPolicy? = nil,
               trigger_type : String = "webhook") : ::Sebas::Orchestration::DSL::Workflow
    actions = (0...actions_count).map do |i|
      ::Sebas::Orchestration::DSL::Action.new("a#{i}", tool_name, "{}", "safe", "", "", 300)
    end
    trigger = if trigger_type == "cron"
                ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", "")
              else
                ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}")
              end
    policy = report ? ::Sebas::Orchestration::DSL::ReportPolicy.new(
      on || ["failed", "stopped"], channel, account, peer, template) : nil
    ::Sebas::Orchestration::DSL::Workflow.new(id, "m11.4 acceptance", true, trigger,
      actions, nil, nil, recovery, nil, policy)
  end

  def hook_bus(hook : String, dispatch : ::Sebas::Plugins::Dispatch) : ::Sebas::Plugins::HookBus
    dispatcher = ::Sebas::Plugins::HookDispatcher.new
    manifest = ::Sebas::Plugins::Manifest.parse(
      %({"schema_version":1,"id":"m114-probe","version":"1.0.0","api_version":"1","hooks":["#{hook}"],"capabilities":["hooks.sensitive"]}))
    dispatcher.subscribe(hook, manifest, "m114-probe")
    dispatcher.dispatch = dispatch
    ::Sebas::Plugins::HookBus.new(dispatcher)
  end

  def report_kinds(store : ::Sebas::Platform::Store::Store, run_id : String) : Array(String)
    store.ledger_replay(run_id).map(&.kind).select(&.starts_with?("report."))
  end

  def report_payload(store : ::Sebas::Platform::Store::Store, run_id : String, kind : String) : JSON::Any
    row = store.ledger_replay(run_id).find { |item| item.kind == kind }
    JSON.parse(unwrap(row).payload.to_s)
  end

  def wait_until(seconds : ::Time::Span = 5.seconds, &condition : -> Bool) : Bool
    deadline = ::Time.instant + seconds
    until ::Time.instant > deadline
      return true if condition.call
      sleep 20.milliseconds
    end
    condition.call
  end

  def wait_terminal(store : ::Sebas::Platform::Store::Store, run_id : String,
                    seconds : ::Time::Span = 5.seconds) : Bool
    wait_until(seconds) { %w[done failed stopped].includes?(store.task_status?(run_id).to_s) }
  end

  def report_yaml(id : String, report_block : String = "", enabled : Bool = true) : String
    <<-YAML
      id: #{id}
      description: m11.4 acceptance
      enabled: #{enabled}
      trigger:
        type: cron
        schedule: "0 9 * * *"
      actions:
        - id: a1
          tool: memory.save
          args: { key: "m114-key", body: "m114-body" }
      #{report_block}
      YAML
  end
end
