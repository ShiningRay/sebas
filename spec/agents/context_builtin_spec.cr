require "spec"
require "file_utils"
require "random/secure"
require "../../src/agents/context/builtin_builder"
require "../../src/agents/context/token_budget"
require "../../src/sessions/context_history"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/agents/transcript_messages"

# M12.7-WP2 #1155（契约 §6 / §11 E4）：内置 ContextBuilder 与现状尾部窗口对照组
# 语义等价；强制不可删段/ReAct/当前输入保留；window 截断显式诊断。

private def cb_scope : Sebas::Context::TrustedScope
  Sebas::Context::TrustedScope.new("agent:main:local:tui:room", "main", turn_id: "turn-1")
end

private def cb_history(count : Int32) : Array(Sebas::Context::TranscriptMessage)
  (1..count).map do |i|
    role = i.odd? ? "user" : "assistant"
    Sebas::Context::TranscriptMessage.new("h#{i}", role, "message-#{i}")
  end
end

private def cb_segments : Array(Sebas::Context::MandatorySegment)
  [
    Sebas::Context::MandatorySegment.new("system", "system prompt", message_id: "seg-system"),
    Sebas::Context::MandatorySegment.new("identity", "identity block", message_id: "seg-identity"),
    Sebas::Context::MandatorySegment.new("memory", "memory block", message_id: "seg-memory"),
    Sebas::Context::MandatorySegment.new("approval", "approval block", message_id: "seg-approval"),
    Sebas::Context::MandatorySegment.new("security", "security block", message_id: "seg-security"),
  ]
end

private def cb_with_tmp(& : Path -> Nil) : Nil
  tmp = Path[Dir.tempdir, "sebas-context-builtin-spec-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(tmp)
  begin
    yield tmp
  ensure
    FileUtils.rm_rf(tmp)
  end
end

describe "内置 ContextBuilder（M12.7-WP2 #1155 E4）" do
  it "E4 默认 window=50 尾部窗口语义、截断诊断与空历史/边界" do
    history = cb_history(60)
    input = Sebas::Context::ContextBuilderInput.new(
      cb_scope, "",
      history: history,
      mandatory_segments: [Sebas::Context::MandatorySegment.new("system", "host system")],
    )
    builder = Sebas::Context::BuiltinContextBuilder.new
    builder.window.should eq(50)
    Sebas::Context::BuiltinContextBuilder::DEFAULT_WINDOW.should eq(50)
    output = builder.build(input)
    builder.validate_output!(input, output)

    output.messages.size.should eq(51)
    output.messages.first.content.should eq("host system")
    output.messages.first.mandatory?.should be_true
    output.messages.first.segment.should eq("system")
    selected = output.messages[1..]
    selected.map(&.message_id).should eq(history.last(50).map(&.id))
    selected.first.content.should eq("message-11")
    selected.last.content.should eq("message-60")

    diag = output.diagnostics
    diag.budget_tokens.should eq(0)
    diag.estimated_tokens.should eq(Sebas::Context::HostBudget.estimate(output.messages))
    if estimated = diag.estimated_tokens
      estimated.should be > 0
    end
    diag.advisory_tokens.should be_nil
    diag.truncated?.should be_true
    range = diag.truncation
    range.should_not be_nil
    if r = range
      r.dropped_messages.should eq(10)
      r.dropped_message_ids.should eq(history.first(10).map(&.id))
      r.window_limit.should eq(50)
      r.reason.should eq("window")
      r.dropped_tokens.should eq(Sebas::Context::TokenEstimate.estimate(history.first(10).map(&.content)))
    end
    output.referenced_memory_ids.should be_empty
    diag.metadata["estimator"].should eq("conservative_v1")
    diag.metadata["window"].should eq("50")
    diag.metadata["builder"].should eq("builtin")

    # <= window：不截断
    small = Sebas::Context::BuiltinContextBuilder.new(window: 5)
    small_input = Sebas::Context::ContextBuilderInput.new(cb_scope, "", history: cb_history(5))
    small_out = small.build(small_input)
    small_out.diagnostics.truncated?.should be_false
    small_out.diagnostics.truncation.should be_nil
    small_out.messages.size.should eq(5)

    # window=0：历史全部被窗口截掉，但宿主段保留
    zero = Sebas::Context::BuiltinContextBuilder.new(window: 0)
    zero_out = zero.build(input)
    zero_out.messages.map(&.content).should eq(["host system"])
    zero_out.diagnostics.truncation.try(&.dropped_messages).should eq(60)
    zero_out.diagnostics.truncation.try(&.window_limit).should eq(0)

    # 输入 history_window 覆盖构造器默认
    override_input = Sebas::Context::ContextBuilderInput.new(
      cb_scope, "", history: cb_history(10), history_window: 3)
    override = Sebas::Context::BuiltinContextBuilder.new(window: 50).build(override_input)
    override.messages.map(&.content).should eq(["message-8", "message-9", "message-10"])
    override.diagnostics.truncation.try(&.window_limit).should eq(3)

    # 空历史不截断
    empty = Sebas::Context::BuiltinContextBuilder.new.build(
      Sebas::Context::ContextBuilderInput.new(cb_scope, ""))
    empty.messages.should be_empty
    empty.diagnostics.truncated?.should be_false
    empty.diagnostics.estimated_tokens.should eq(0)

    # 负 window / 非法输入窗口 fail-closed
    err = expect_raises(Sebas::Context::ContractError) { Sebas::Context::BuiltinContextBuilder.new(window: -1) }
    err.code.should eq("invalid_input")
    bad_input = Sebas::Context::ContextBuilderInput.new(cb_scope, "", history: cb_history(2), history_window: -1)
    err2 = expect_raises(Sebas::Context::ContractError) { Sebas::Context::BuiltinContextBuilder.new.build(bad_input) }
    err2.code.should eq("invalid_input")
  end

  it "E4 与既有 TranscriptMessages 尾部窗口对照组语义等价（含来源标记与 role 映射）" do
    cb_with_tmp do |tmp|
      store = Sebas::Platform::Store::Store.new(tmp / "sebas.db")
      begin
        session = "agent:main:local:tui:equivalence"
        source = Sebas::Platform::Bus::MessageSource.new(
          "email", "acc-1", "peer@example.com",
          conversation_type: "p2p", sender_id: "sender-1", sender_name: "Alice")
        store.append_transcript(session, "user", "u1", source)
        store.append_transcript(session, "agent", "a1")
        store.append_transcript(session, "tool", "t1")
        store.append_transcript(session, "user", "u2")
        store.append_transcript(session, "agent", "a2")
        store.append_transcript(session, "user", "u3")

        rows = store.transcripts(session)
        enriched = Sebas::Agents::TranscriptMessages.enrich(rows, store)
        # 现状对照组：取数后 .last(window) 直接映射为 provider 消息（既有 Gateway#turn_history 基线）。
        baseline = Sebas::Agents::TranscriptMessages.build(enriched.last(3))
        loaded = Sebas::Sessions::ContextHistory.load(store, session)
        input = Sebas::Context::ContextBuilderInput.new(
          cb_scope, "",
          history: loaded.view,
          history_window: 3,
        )
        output = Sebas::Context::BuiltinContextBuilder.new(window: 3).build(input)
        output.messages.map { |message| {message.role, message.content} }.should eq(
          baseline.map { |message| {message.role, message.content} })
        output.messages.size.should eq(3)
        output.messages.map(&.role).should eq(["user", "assistant", "user"])
        output.diagnostics.truncation.try(&.dropped_messages).should eq(3)
        output.diagnostics.truncation.try(&.dropped_message_ids).should eq(rows.first(3).map(&.id.to_s))
      ensure
        store.close
      end
    end
  end

  it "E4 强制不可删段、ReAct 中间消息与当前输入保留；重复输入不重复追加" do
    history = cb_history(4)
    react = [
      Sebas::Context::ContextMessage.new("assistant", "tool call step", mandatory: true),
      Sebas::Context::ContextMessage.new("user", "steer mid-turn"),
    ]
    input = Sebas::Context::ContextBuilderInput.new(
      cb_scope, "fresh question",
      history: history,
      mandatory_segments: cb_segments,
      react_messages: react,
      memory: [Sebas::Context::MemoryEntryView.new("mem-1", "fact", "secret body")],
      round: 2,
    )
    output = Sebas::Context::BuiltinContextBuilder.new(window: 2).build(input)
    Sebas::Context::BuiltinContextBuilder.new(window: 2).validate_output!(input, output)

    # 宿主段原样按序；随后 window 尾部历史；当前输入；最后 ReAct 中间消息。
    output.messages[0, 5].map(&.segment).should eq(["system", "identity", "memory", "approval", "security"])
    output.messages[0, 5].map(&.content).should eq(cb_segments.map(&.content))
    output.messages[0, 5].all?(&.mandatory?).should be_true
    output.messages[5, 2].map(&.content).should eq(["message-3", "message-4"])
    output.messages[7].role.should eq("user")
    output.messages[7].content.should eq("fresh question")
    output.messages[8].content.should eq("tool call step")
    output.messages[8].mandatory?.should be_true
    output.messages[9].content.should eq("steer mid-turn")

    # 当前输入已在尾部历史精确出现：不重复追加
    dup_input = Sebas::Context::ContextBuilderInput.new(
      cb_scope, "message-3", history: cb_history(3))
    dup_out = Sebas::Context::BuiltinContextBuilder.new(window: 2).build(dup_input)
    dup_out.messages.map(&.content).should eq(["message-2", "message-3"])

    # 来源标记行以 `\n<current_input>` 结尾：视为已包含，不重复追加
    tagged = Sebas::Context::TrustedScope.new("agent:main:local:tui:room", "main")
    tagged_history = [
      Sebas::Context::TranscriptMessage.new(
        "h1", "user", "[source channel=email account=a peer=p time=t]\nquestion"),
    ]
    tagged_out = Sebas::Context::BuiltinContextBuilder.new(window: 5).build(
      Sebas::Context::ContextBuilderInput.new(tagged, "question", history: tagged_history))
    tagged_out.messages.size.should eq(1)

    # 预算截断下也不得丢弃 mandatory / ReAct / 当前输入
    required_tokens = Sebas::Context::TokenEstimate.estimate(
      cb_segments.map(&.content) + ["fresh question"] + react.map(&.content))
    tight = Sebas::Context::ContextBuilderInput.new(
      cb_scope, "fresh question",
      history: history,
      mandatory_segments: cb_segments,
      react_messages: react,
      budget: Sebas::Context::TokenBudget.new(max_tokens: required_tokens.to_i32),
    )
    tight_out = Sebas::Context::BuiltinContextBuilder.new(window: 4).build(tight)
    tight_out.messages.first(5).map(&.content).should eq(cb_segments.map(&.content))
    tight_out.messages.last(3).map(&.content).should eq(
      ["fresh question", "tool call step", "steer mid-turn"])
    tight_out.diagnostics.truncation.try(&.dropped_messages).should eq(4)
  end

  it "E4 memory.window 配置取值口与默认 50；window_for 使用 config 快照" do
    default_cfg = Sebas::Platform::Config::Loader.from_content(
      "agents:\n  main:\n    model: fake/chat\n")
    Sebas::Context::BuiltinContextBuilder.window_for(default_cfg, "main").should eq(50)
    Sebas::Context::BuiltinContextBuilder.window_for(default_cfg, "ghost").should eq(50)

    custom = Sebas::Platform::Config::Loader.from_content(<<-YAML)
      agents:
        main:
          model: fake/chat
        writer:
          model: fake/chat
          memory:
            window: 7
      YAML
    Sebas::Context::BuiltinContextBuilder.window_for(custom, "main").should eq(50)
    Sebas::Context::BuiltinContextBuilder.window_for(custom, "writer").should eq(7)
    Sebas::Context::BuiltinContextBuilder.from_config(custom, "writer").window.should eq(7)
  end
end
