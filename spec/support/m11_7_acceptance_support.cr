# frozen_string_literal: true

# M11.7 独立验收（#1214）公共夹具：隔离临时目录、脚本化 provider、Gateway 与
# 直接 Engine harness。仅在临时目录与本地回环服务运行，不访问外部网络。

require "file_utils"
require "http/client"
require "json"
require "random/secure"
require "log/spec"
require "../../src/sebas"
require "../../src/platform/cli/gateway"
require "../../src/orchestration/engine"
require "../../src/orchestration/run_end_compaction"
require "../../src/sessions/compaction/run_terminal_sealer"
require "../../src/plugins/hook_bus"
require "../../src/plugins/hook_dispatcher"
require "../../src/plugins/manifest"
require "./gateway_spec_helper"

# Linux spec 二进制链接属性：同 M11.3 验收夹具（#962），取消默认 -rdynamic 导出，
# 避免验收 spec 增长后 ld.so 版本表越界报 xmlFree 假性链接错误。
# 仅 Linux 生效（Apple ld64 不认 --no-export-dynamic，见 M11.3 夹具说明）。
{% if flag?(:linux) %}
  @[Link(ldflags: "-Wl,--no-export-dynamic")]
{% end %}
lib M117NoExportDynamic
  fun getenv(name : UInt8*) : UInt8*
end

# 脚本化 provider：压缩器提示词命中时记录并返回摘要（可注入失败/回调）；
# 其它请求（fork 成员）返回固定文本并计数。
class M117Provider < ::Sebas::Providers::Provider
  getter compaction_requests = [] of Array(::Sebas::Providers::Message)
  getter other_requests = 0
  property? fail_compaction = false
  property summary = "M11.7 终态摘要"
  property on_compaction : Proc(Nil)? = nil

  def initialize(model : String)
    super(model)
    @mutex = Mutex.new
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    compaction = messages.first?.try(&.content).to_s.includes?("你是会话压缩器")
    if compaction
      callback = nil.as(Proc(Nil)?)
      fail = false
      summary = ""
      @mutex.synchronize do
        @compaction_requests << messages
        callback = @on_compaction
        fail = @fail_compaction
        summary = @summary
      end
      callback.try(&.call)
      return ::Sebas::Providers::Completion.error("compaction provider down") if fail
      ::Sebas::Providers::Completion.new(summary, nil)
    else
      @mutex.synchronize { @other_requests += 1 }
      ::Sebas::Providers::Completion.new("fork member done", nil)
    end
  end
end

# 确定性压缩器桩（直接 Engine 验收用；不调 LLM）。
class M117FixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0
  getter transcripts = [] of Array(String)

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    @transcripts << transcript
    ::Sebas::Sessions::Compaction::CompactionResult.new("m117 终态摘要 #{transcript.size} 条", 15, 0)
  end
end

class M117FailingCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    raise ::Sebas::Sessions::Compaction::CompactionError.new("m117 compactor down")
  end
end

# 直接 Engine 验收用追加工具：写一行原文后可选回调/阻塞（并发与 stopped 注入）。
class M117AppendTool < ::Sebas::Tools::Tool
  getter calls = 0
  property text : String? = nil
  property? fail_after_append = false
  property on_after_append : Proc(Nil)? = nil
  property gate : Channel(Nil)? = nil

  def initialize(name : String = "m117.append")
    super(name, "append a transcript row to the run session",
      ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls += 1
    content = @text || args["text"]?.try(&.as_s?) || "m117 row #{@calls}"
    ctx.store.append_transcript(ctx.session_key, "system", content)
    @on_after_append.try(&.call)
    if gate = @gate
      select
      when gate.receive
      when timeout(5.seconds)
      end
    end
    if @fail_after_append
      return ::Sebas::Tools::ToolResult.fail("m117 intentional failure", "m117_failed",
        ::Sebas::Tools::ErrorCategory::Permanent)
    end
    ::Sebas::Tools::ToolResult.success("appended")
  end
end

# 登记失败注入：touch 直接抛错，验证 run 启动与终态不被登记失败阻塞。
class M117FailingLifecycle < ::Sebas::Sessions::Lifecycle::Store
  def touch(session_key : String, agent_id : String, kind : String = "user",
            fork_id : String? = nil, conversation_type : String? = nil) : Nil
    raise "m117 lifecycle touch down"
  end
end

# 观察型 hook 桩（记录 session.compact.before / after）。
class M117RecordingDispatch < ::Sebas::Plugins::Dispatch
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

module M117Acc
  extend self

  def tmp_dir(name : String) : Path
    raise "PATH unavailable" if M117NoExportDynamic.getenv("PATH".to_unsafe).null?
    dir = Path[Dir.tempdir, "sebas-m117-acceptance", "#{name}-#{Random::Secure.hex(5)}"]
    FileUtils.mkdir_p(dir)
    dir
  end

  def config(idle_min_tokens : Int32 = 1, scribe_enabled : Bool = true,
             scribe_min_tokens : Int32 = 1, token_enabled : Bool = false) : ::Sebas::Platform::Config::Config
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
            idle: { min_tokens: #{idle_min_tokens} }
            token: { enabled: #{token_enabled} }
        scribe:
          model: fake/scribe
          compaction:
            idle: { enabled: #{scribe_enabled}, min_tokens: #{scribe_min_tokens} }
            token: { enabled: #{token_enabled} }
      bindings:
        - { channel: email, account: test-acc, peer: "*", agent: main }
        - { channel: email, account: test-acc, peer: "*", agent: scribe }
      YAML
    ::Sebas::Platform::Config::Loader.from_content(yaml)
  end

  def with_config(config : ::Sebas::Platform::Config::Config, &)
    previous = ::Sebas::Platform::Config::CURRENT.get
    ::Sebas::Platform::Config::CURRENT.set(config)
    yield
  ensure
    ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
  end

  def with_config_yaml(yaml : String, &)
    with_config(::Sebas::Platform::Config::Loader.from_content(yaml)) { yield }
  end

  def gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
              provider : M117Provider) : ::Sebas::Platform::CLI::Gateway
    ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
      provider.as(::Sebas::Providers::Provider)
    end
  end

  def gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
              providers : Hash(String, M117Provider)) : ::Sebas::Platform::CLI::Gateway
    ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
      provider = providers[agent.model]? ||
                 raise "M11.7 acceptance: missing provider for model #{agent.model}"
      provider.as(::Sebas::Providers::Provider)
    end
  end

  def with_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                   provider : M117Provider, &block : ::Sebas::Platform::CLI::Gateway -> Nil) : Nil
    previous = ::Sebas::Platform::Config::CURRENT.get
    gw = gateway(config, dir, provider)
    begin
      block.call(gw)
    ensure
      gw.shutdown
      ::Sebas::Platform::Config::CURRENT.set(previous)
      FileUtils.rm_rf(dir)
    end
  end

  def with_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                   providers : Hash(String, M117Provider),
                   &block : ::Sebas::Platform::CLI::Gateway -> Nil) : Nil
    previous = ::Sebas::Platform::Config::CURRENT.get
    gw = gateway(config, dir, providers)
    begin
      block.call(gw)
    ensure
      gw.shutdown
      ::Sebas::Platform::Config::CURRENT.set(previous)
      FileUtils.rm_rf(dir)
    end
  end

  def write_workflow(dir : Path, id : String, yaml : String) : Nil
    FileUtils.mkdir_p(dir / "workflows")
    File.write(dir / "workflows" / "#{id}.yaml", yaml)
  end

  def workflow_yaml(id : String, actions : String, agent : String? = nil,
                    compaction : String? = nil, webhook : Bool = false,
                    report : String? = nil) : String
    trigger = webhook ? "  type: webhook\n  source: #{id}" : "  type: cron\n  schedule: \"0 9 * * *\""
    agent_line = agent ? "agent: #{agent}\n" : ""
    compaction_line = compaction ? "compaction:\n  seal_on_run_end: #{compaction}\n" : ""
    report_block = report ? "report:\n#{report}" : ""
    <<-YAML
      id: #{id}
      enabled: true
      #{agent_line}#{compaction_line}trigger:
      #{trigger}
      actions:
      #{actions}
      #{report_block}
      YAML
  end

  def fork_actions(extra : String = "") : String
    <<-YAML
        - id: a0
          tool: fork
          args:
            task: "summarize"
            count: 1
            mode: allSettled
            deadline: 60
      #{extra}
      YAML
  end

  def empty_actions : String
    <<-YAML
        - id: a0
          tool: memory.save
          args: { key: "m117-key", body: "m117-body" }
      YAML
  end

  def failing_actions : String
    fork_actions(<<-YAML)
        - id: a1
          tool: memory.save
          args: { kind: "session" }
      YAML
  end

  def write_fork_workflow(dir : Path, id : String, agent : String? = nil,
                          compaction : String? = nil, webhook : Bool = false,
                          report : String? = nil) : Nil
    write_workflow(dir, id, workflow_yaml(id, fork_actions, agent, compaction, webhook, report))
  end

  def write_empty_workflow(dir : Path, id : String, agent : String? = nil,
                           compaction : String? = nil, webhook : Bool = false,
                           report : String? = nil) : Nil
    write_workflow(dir, id, workflow_yaml(id, empty_actions, agent, compaction, webhook, report))
  end

  def write_failing_workflow(dir : Path, id : String, agent : String? = nil,
                             compaction : String? = nil, webhook : Bool = false,
                             report : String? = nil) : Nil
    write_workflow(dir, id, workflow_yaml(id, failing_actions, agent, compaction, webhook, report))
  end

  def wait_done(gateway : ::Sebas::Platform::CLI::Gateway, run_id : String,
                timeout : ::Time::Span = 15.seconds) : Bool
    wait_for(timeout) { gateway.store.task_status?(run_id) == "done" }
  end

  def wait_terminal(gateway : ::Sebas::Platform::CLI::Gateway, run_id : String,
                    timeout : ::Time::Span = 15.seconds) : Bool
    wait_for(timeout) do
      status = gateway.store.task_status?(run_id)
      !status.nil? && %w[done failed stopped cancelled].includes?(status)
    end
  end

  def wait_sealed(gateway : ::Sebas::Platform::CLI::Gateway, session : String,
                  count : Int32 = 1, timeout : ::Time::Span = 15.seconds) : Bool
    wait_for(timeout) { gateway.store.sealed_topic_segments(session, count + 5).size >= count }
  end

  def direct_env(name : String, tool : M117AppendTool,
                 with_lifecycle : Bool = true)
    dir = tmp_dir(name)
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
    registry = ::Sebas::Tools::Registry.new
    registry.register(tool)
    executor = ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new)
    engine = ::Sebas::Orchestration::Engine.new(store, executor,
      lifecycle: with_lifecycle ? lifecycle : nil)
    {store, lifecycle, engine, dir}
  end

  def direct_workflow(id : String, tool_name : String = "m117.append",
                      action_count : Int32 = 1,
                      compaction : ::Sebas::Orchestration::DSL::CompactionPolicy? = nil) : ::Sebas::Orchestration::DSL::Workflow
    actions = (0...action_count).map do |i|
      ::Sebas::Orchestration::DSL::Action.new("a#{i}", tool_name, "{}", "", "", "", 300)
    end
    trigger = ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", "")
    ::Sebas::Orchestration::DSL::Workflow.new(id, "m11.7 acceptance", true, trigger,
      actions, nil, nil, nil, compaction)
  end

  def wire_terminal_seal(engine : ::Sebas::Orchestration::Engine,
                         store : ::Sebas::Platform::Store::Store,
                         lifecycle : ::Sebas::Sessions::Lifecycle::Store,
                         compactor : ::Sebas::Sessions::Compaction::SessionCompactor,
                         outcomes : Array(String),
                         runner : ::Sebas::Sessions::Compaction::CompactionRunner? = nil) : Nil
    runner ||= ::Sebas::Sessions::Compaction::CompactionRunner.new
    engine.on_run_terminal_seal = ->(wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, ctx : String, _status : String, _fa : String?, _e : String?) do
      config = ::Sebas::Platform::Config::CURRENT.get
      if ::Sebas::Orchestration::RunEndCompaction.applicable?(wf, ctx, config)
        settings = ::Sebas::Sessions::Compaction::Settings.resolve(
          config, ::Sebas::Orchestration::RunEndCompaction.agent_id(wf))
        result = ::Sebas::Sessions::Compaction::RunTerminalSealer.new(store, lifecycle).seal(
          ctx, settings.min_tokens, runner, compactor)
        outcomes << result.outcome
      else
        outcomes << "not_applicable"
      end
      nil
    end
  end

  def compact_hook_bus : {::Sebas::Plugins::HookBus, M117RecordingDispatch}
    rec = M117RecordingDispatch.new
    dispatcher = ::Sebas::Plugins::HookDispatcher.new
    dispatcher.dispatch = rec
    manifest = ::Sebas::Plugins::Manifest.parse(
      %({"schema_version":1,"id":"m117-hooks","version":"1.0.0","api_version":"1","hooks":["session.compact.before","session.compact.after"],"capabilities":["hooks.sensitive"]}))
    %w[session.compact.before session.compact.after].each do |hook|
      dispatcher.subscribe(hook, manifest, "m117-hooks")
    end
    {::Sebas::Plugins::HookBus.new(dispatcher), rec}
  end

  def wait_hooks(rec : M117RecordingDispatch, count : Int32,
                 timeout : ::Time::Span = 2.seconds) : Nil
    deadline = ::Time.instant + timeout
    until rec.hooks_seen.size >= count
      break if ::Time.instant >= deadline
      sleep 10.milliseconds
    end
  end

  def ledger_kinds(store : ::Sebas::Platform::Store::Store, run_id : String) : Array(String)
    store.ledger_replay(run_id).map(&.kind)
  end

  def unwrap(value : T?, file = __FILE__, line = __LINE__) : T forall T
    raise ::Spec::AssertionFailed.new("expected value not to be nil", file, line) if value.nil?
    value
  end
end
