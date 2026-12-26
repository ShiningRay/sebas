require "spec"
require "file_utils"
require "random/secure"
require "log/spec"
require "../../src/agents/context/turn_runtime"
require "../../src/agents/runtime"
require "../../src/channels/registry"
require "../../src/platform/store/store"
require "../../src/plugins/hook_bus"
require "../../src/plugins/hook_dispatcher"
require "../../src/plugins/manifest"
require "../../src/plugins/dispatch"
require "../../src/plugins/registry"
require "../../src/plugins/runner"
require "../../src/providers/fake_provider"
require "../../src/tools/registry"
require "../../src/tools/executor"

# WP3 每轮上下文接线核心行为（M12.7-WP3 #1156，E7–E9）：
# 宿主转换、不可删段/ReAct/当前输入、失败 fail-closed 与 builtin 回退可见、
# 请求变换冲突拒绝与同 turn 快照。

private def ctw_scope : Sebas::Context::TrustedScope
  Sebas::Context::TrustedScope.new("agent:main:acc:email:u@example.com", "main", turn_id: "turn:e1")
end

private def ctw_host_segments : Array(Sebas::Context::MandatorySegment)
  [
    Sebas::Context::MandatorySegment.new("identity", "identity block", "system", "host:identity"),
    Sebas::Context::MandatorySegment.new("soul", "soul block", "system", "host:soul"),
    Sebas::Context::MandatorySegment.new("memory", "memory block", "system", "host:memory"),
    Sebas::Context::MandatorySegment.new("user", "user block", "system", "host:user"),
    Sebas::Context::MandatorySegment.new("system", "tool protocol", "system", "host:tool_system"),
    Sebas::Context::MandatorySegment.new("approval", "approval boundary", "system", "host:tool_approval"),
    Sebas::Context::MandatorySegment.new("security", "security boundary", "system", "host:tool_security"),
  ]
end

private def ctw_history : Sebas::Context::TranscriptView
  Sebas::Context::TranscriptView.new([
    Sebas::Context::TranscriptMessage.new("h1", "user", "old one"),
    Sebas::Context::TranscriptMessage.new("h2", "assistant", "old two"),
  ])
end

private def ctw_capture_history : Sebas::Context::TranscriptView
  Sebas::Context::TranscriptView.new(ctw_history.messages + [
    Sebas::Context::TranscriptMessage.new("h3", "user", "latest question"),
  ])
end

private def ctw_settings(on_error : String = "fail_closed") : Sebas::Context::Settings::Resolved
  Sebas::Context::Settings::Resolved.new("plugin:ctx", "builtin", on_error, 0)
end

private def ctw_topic_segment : Sebas::Context::MandatorySegment
  Sebas::Context::MandatorySegment.new("system", "topic summary", "system", "topic-summary")
end

private class CtwCaptureBuilder < Sebas::Context::ContextBuilder
  getter calls = [] of NamedTuple(round: Int32, react: Array(String), mandatory: Array(String))

  property fail_code : String? = nil
  property? drop_react : Bool = false
  property? drop_identity : Bool = false
  property? drop_current : Bool = false

  def build(input : Sebas::Context::ContextBuilderInput) : Sebas::Context::ContextBuilderOutput
    @calls << {
      round:     input.round,
      react:     input.react_messages.map(&.content),
      mandatory: input.mandatory_segments.map(&.kind),
    }
    if code = @fail_code
      raise Sebas::Context::ContractError.new(code, "simulated builder failure")
    end
    built = Sebas::Context::BuiltinContextBuilder.new(window: input.history_window || 50).build(input)
    messages = built.messages
    if @drop_react
      messages = messages.reject { |message| message.mandatory? && message.segment.nil? }
    end
    if @drop_identity
      messages = messages.reject { |message| message.segment == "identity" }
    end
    if @drop_current
      current = input.current_input
      messages = messages.reject do |message|
        message.role == "user" && (message.content == current || message.content.ends_with?("\n#{current}"))
      end
    end
    Sebas::Context::ContextBuilderOutput.new(messages, built.referenced_memory_ids, built.diagnostics)
  end
end

private class CtwStubDispatch < Sebas::Plugins::Dispatch
  property replacement : String? = nil

  def initialize
    super(Sebas::Plugins::Registry.new, Sebas::Plugins::Runner.new(["stub-interpreter"]))
  end

  def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                           payload : JSON::Any, idempotency_key : String? = nil) : Sebas::Plugins::CallOutcome
    if raw = @replacement
      Sebas::Plugins::CallOutcome.success(JSON.parse(raw), 1)
    else
      Sebas::Plugins::CallOutcome.success(nil, 1)
    end
  end
end

private class CtwProvider < Sebas::Providers::Provider
  getter seen = [] of Array(Sebas::Providers::Message)

  def initialize(@scripts : Array(String))
    super("fake/chat")
  end

  def complete(messages : Array(Sebas::Providers::Message)) : Sebas::Providers::Completion
    @seen << messages
    idx = @seen.size - 1
    Sebas::Providers::Completion.new(@scripts[idx]? || "final", nil)
  end
end

private def ctw_runtime(builder : Sebas::Context::ContextBuilder, on_error : String = "fail_closed",
                        budget : Int32 = 0, history : Sebas::Context::TranscriptView = ctw_history) : Sebas::Context::TurnRuntime
  snapshot = Sebas::Context::BuilderSnapshot.plugin("ctx", builder, "1.0.0")
  mandatory = ctw_host_segments + [ctw_topic_segment]
  memory = Sebas::Context::MemoryView.new([
    Sebas::Context::MemoryEntryView.new("memory:soul", "soul", "soul block", source: "layer"),
  ])
  Sebas::Context::TurnRuntime.new(
    ctw_scope,
    ctw_settings(on_error),
    snapshot,
    mandatory,
    ctw_host_segments,
    history,
    memory,
    Sebas::Context::ModelContext.new("fake", "chat"),
    Sebas::Context::TokenBudget.new(max_tokens: budget),
    50,
    "latest question",
  )
end

private def ctw_with_store(& : Sebas::Platform::Store::Store, String -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-ctw-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
  begin
    yield store, "agent:main:acc:email:u@example.com"
  ensure
    store.close
    FileUtils.rm_rf(dir)
  end
end

describe "Context::TurnRuntime（M12.7-WP3 #1156 E7–E9）" do
  it "E7 每轮调用 ContextBuilder；宿主强制段合并回单 system，话题摘要独立，ReAct/当前输入保留" do
    builder = CtwCaptureBuilder.new
    runtime = ctw_runtime(builder, history: ctw_capture_history)
    first = runtime.build_round([] of Sebas::Context::ContextMessage, 1)
    first.ok?.should be_true
    first.round.should eq(1)
    builder.calls.size.should eq(1)
    builder.calls.first[:round].should eq(1)
    builder.calls.first[:mandatory].should eq(
      ["identity", "soul", "memory", "user", "system", "approval", "security", "system"])
    first.messages[0].role.should eq("system")
    first.messages[0].content.should eq(ctw_host_segments.map(&.content).join("\n\n"))
    first.messages[1].role.should eq("system")
    first.messages[1].content.should eq("topic summary")
    first.messages.last.role.should eq("user")
    first.messages.last.content.should eq("latest question")
    first.messages.size.should eq(5)

    react = [
      Sebas::Context::ContextMessage.new("assistant", "tool call", mandatory: true),
      Sebas::Context::ContextMessage.new("user", "tool result (memory.save): ok", mandatory: true),
      Sebas::Context::ContextMessage.new("user", "[steer] correction", mandatory: true),
    ]
    second = runtime.build_round(react, 2)
    second.ok?.should be_true
    builder.calls.size.should eq(2)
    builder.calls[1][:round].should eq(2)
    builder.calls[1][:react].should eq(["tool call", "tool result (memory.save): ok", "[steer] correction"])
    second.messages.last(3).map(&.content).should eq(builder.calls[1][:react])
  end

  it "E7 插件删除宿主强制段/ReAct 中间消息被宿主校验拒绝（fail-closed）" do
    builder = CtwCaptureBuilder.new
    builder.drop_identity = true
    runtime = ctw_runtime(builder)
    failed = runtime.build_round([] of Sebas::Context::ContextMessage, 1)
    failed.ok?.should be_false
    failed.error_code.should eq("authority_violation")
    failed.messages.should be_empty

    react_builder = CtwCaptureBuilder.new
    react_builder.drop_react = true
    react_runtime = ctw_runtime(react_builder)
    react = [Sebas::Context::ContextMessage.new("assistant", "tool call", mandatory: true)]
    failed_react = react_runtime.build_round(react, 1)
    failed_react.ok?.should be_false
    failed_react.error_code.should eq("authority_violation")
  end

  it "E8 插件失败默认 fail-closed：结构化错误码、无 Provider 消息、审计日志不含正文" do
    builder = CtwCaptureBuilder.new
    builder.fail_code = "invalid_output"
    runtime = ctw_runtime(builder)
    ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
      failed = runtime.build_round([] of Sebas::Context::ContextMessage, 1)
      failed.ok?.should be_false
      failed.error_code.should eq("invalid_output")
      failed.fallback_used?.should be_false
      failed.audit["event"].as_s.should eq("context_round")
      failed.audit["failure_code"].as_s.should eq("invalid_output")
      failed.audit["fallback_used"].as_bool.should be_false
      logs.check(:error, /audit: context failure/)
      entry = logs.entry
      entry.message.should contain("invalid_output")
      entry.message.should_not contain("latest question")
      entry.message.should_not contain("identity block")
    end
  end

  it "E8 显式 on_error=builtin 有界回退：诊断/审计 fallback_used 可见并生成响应尾注" do
    builder = CtwCaptureBuilder.new
    builder.fail_code = "contract_unavailable"
    runtime = ctw_runtime(builder, on_error: "builtin", history: ctw_capture_history)
    ::Log.capture("sebas.agents.context.runtime", :warn) do |logs|
      react = [Sebas::Context::ContextMessage.new("assistant", "tool call", mandatory: true)]
      built = runtime.build_round(react, 2)
      built.ok?.should be_true
      built.fallback_used?.should be_true
      built.error_code.should eq("contract_unavailable")
      built.diagnostics.try(&.fallback_used?).should be_true
      built.diagnostics.try(&.warnings).try(&.any?(&.includes?("builtin fallback"))).should be_true
      built.messages.first.content.should contain("identity block")
      built.messages.last.content.should eq("tool call")
      built.audit["fallback_used"].as_bool.should be_true
      built.audit["primary_error_code"].as_s.should eq("contract_unavailable")
      runtime.fallback_used?.should be_true
      runtime.fallback_notice.should eq("[context fallback: builtin after contract_unavailable]")
      logs.check(:warn, /audit: context fallback/)
      logs.entry.message.should_not contain("identity block")
    end
  end

  it "E8 回退也失败时 fail-closed 并保留主/回退错误审计；丢当前输入被拒绝" do
    failing = CtwCaptureBuilder.new
    failing.fail_code = "invalid_output"
    tiny_budget = Sebas::Context::TokenEstimate.estimate(
      (ctw_host_segments + [ctw_topic_segment]).map(&.content)).to_i32
    runtime = ctw_runtime(failing, on_error: "builtin", budget: tiny_budget)
    built = runtime.build_round([] of Sebas::Context::ContextMessage, 1)
    built.ok?.should be_false
    built.error_code.should eq("budget_exceeded")
    built.audit["fallback_used"].as_bool.should be_true
    built.audit["failure_code"].as_s.should eq("budget_exceeded")

    dropping = CtwCaptureBuilder.new
    dropping.drop_current = true
    runtime2 = ctw_runtime(dropping, history: ctw_capture_history)
    failed = runtime2.build_round([] of Sebas::Context::ContextMessage, 1)
    failed.ok?.should be_false
    failed.error_code.should eq("authority_violation")
  end

  it "E9 with_topic_context 保留同一配置/插件版本快照与回退可见状态" do
    builder = CtwCaptureBuilder.new
    builder.fail_code = "invalid_output"
    runtime = ctw_runtime(builder, on_error: "builtin")
    first = runtime.build_round([] of Sebas::Context::ContextMessage, 1)
    first.fallback_used?.should be_true
    runtime.fallback_used?.should be_true
    notice = runtime.fallback_notice

    topic = Sebas::Context::TranscriptView.new([
      Sebas::Context::TranscriptMessage.new("t1", "user", "open row"),
    ])
    mandatory = ctw_host_segments + [
      Sebas::Context::MandatorySegment.new("system", "new summary", "system", "topic-summary"),
    ]
    rebuilt = runtime.with_topic_context(topic, mandatory)
    rebuilt.fallback_used?.should be_true
    rebuilt.fallback_notice.should eq(notice)
    builder.fail_code = nil
    result = rebuilt.build_round([] of Sebas::Context::ContextMessage, 1)
    result.ok?.should be_true
    builder.calls.size.should eq(2)
    result.messages[1].content.should eq("new summary")
    result.messages.none? { |message| message.content == "old one" }.should be_true
  end

  it "E9 llm.request.before 只允许观察；尝试 system_append 改写 messages 时结构化拒绝且不调用 Provider" do
    ctw_with_store do |store, session|
      dispatcher = Sebas::Plugins::HookDispatcher.new
      dispatch = CtwStubDispatch.new
      dispatcher.dispatch = dispatch
      manifest = Sebas::Plugins::Manifest.parse(%({"schema_version":1,"id":"hooky","version":"1.0.0","api_version":"1","hooks":["llm.request.before"],"capabilities":["hooks.sensitive"]}))
      dispatcher.subscribe("llm.request.before", manifest)
      hook_bus = Sebas::Plugins::HookBus.new(dispatcher)

      provider = CtwProvider.new(["final answer"])
      channels = Sebas::Channels::Registry.new
      executor = Sebas::Tools::Executor.new(Sebas::Tools.default_registry(channels), channels)
      runtime = Sebas::Agents::AgentRuntime.new(store, nil)
      runtime.hook_bus = hook_bus
      runtime.context_runtime = ctw_runtime(CtwCaptureBuilder.new, history: ctw_capture_history)
      turn = Sebas::Agents::TurnContext.new(session, "turn:e1", 1_i64)

      dispatch.replacement = %({"verdict":"allow","payload":{"provider":"fake","model":"chat","message_count":5,"system_append":"hook extra"}})
      ::Log.capture("sebas.agents.context.runtime", :error) do |logs|
        conflicted = runtime.run(session, turn, provider, executor, [] of Sebas::Providers::Message, nil, "e1")
        conflicted.should eq("(context error: authority_violation)")
        provider.seen.should be_empty
        logs.check(:error, /audit: context request conflict/)
        logs.entry.message.should contain("authority_violation")
      end

      dispatch.replacement = nil
      observed = runtime.run(session, turn, provider, executor, [] of Sebas::Providers::Message, nil, "e1")
      observed.should eq("final answer")
      provider.seen.size.should eq(1)
      provider.seen.first.none? { |message| message.content == "hook extra" }.should be_true
    end
  end
end
