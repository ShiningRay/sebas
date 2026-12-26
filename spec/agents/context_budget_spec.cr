require "spec"
require "json"
require "../../src/agents/context/token_budget"

# M12.7-WP2 #1155（契约 §6 / §11 E5）：宿主统一保守 token 估算、插件 advisory 只作建议、
# 宿主最终校验截断/拒绝与可审计脱敏诊断。

private def cbud_scope : Sebas::Context::TrustedScope
  Sebas::Context::TrustedScope.new("agent:main:local:tui:room", "main")
end

private def cbud_msg(role : String, content : String, id : String,
                     mandatory : Bool = false, segment : String? = nil) : Sebas::Context::ContextMessage
  Sebas::Context::ContextMessage.new(role, content,
    message_id: id, mandatory: mandatory, segment: segment)
end

describe "宿主 token 估算与预算策略（M12.7-WP2 #1155 E5）" do
  it "E5 保守估算口径样例：CJK 1 token/字、其余约 4 字符 1 token、空串与混合" do
    estimate = ->(text : String) { Sebas::Context::TokenEstimate.estimate(text) }
    estimate.call("").should eq(0)
    estimate.call("a").should eq(1)
    estimate.call("abcd").should eq(1)
    estimate.call("abcde").should eq(2)
    estimate.call("中").should eq(1)
    estimate.call("中文").should eq(2)
    estimate.call("a中文b").should eq(3)
    estimate.call("abcd中文").should eq(3)
    Sebas::Context::TokenEstimate.estimate(["abcd", "中文", ""]).should eq(3)
    Sebas::Context::TokenEstimate.estimate_messages([
      cbud_msg("user", "abcd", "m1"),
      cbud_msg("assistant", "中文", "m2"),
    ]).should eq(3)
    Sebas::Context::TokenEstimate.estimate_mandatory_segments([
      Sebas::Context::MandatorySegment.new("system", "abcd"),
    ]).should eq(1)

    Sebas::Context::TokenEstimate.prefix_within_budget("abcd中文", 2).should eq("abcd中")
    Sebas::Context::TokenEstimate.prefix_within_budget("abcdefgh", 2).should eq("abcdefgh")
    Sebas::Context::TokenEstimate.prefix_within_budget("abcdefghi", 2).should eq("abcdefgh")
    Sebas::Context::TokenEstimate.prefix_within_budget("中文", 1).should eq("中")
    Sebas::Context::TokenEstimate.prefix_within_budget("中文", 0).should eq("")
  end

  it "E5 插件 advisory 仅记录不生效：低估被宿主截断、伪造预算被覆盖、诊断脱敏" do
    secret = "sk-test-SENSITIVE-CONTENT-123"
    mandatory = cbud_msg("system", "host system block", "seg-system", mandatory: true, segment: "system")
    history = [
      cbud_msg("user", "old one", "h1"),
      cbud_msg("assistant", "old two", "h2"),
      cbud_msg("user", "kept three #{secret}", "h3"),
    ]
    current = cbud_msg("user", "latest input #{secret}", "current_input")
    react = cbud_msg("assistant", "react tool step", "react-1", mandatory: true)
    messages = [mandatory] + history + [current, react]
    protected_tokens = Sebas::Context::TokenEstimate.estimate_messages([mandatory, current, react])
    kept_tokens = protected_tokens + Sebas::Context::TokenEstimate.estimate_messages([history[2]])
    budget = Sebas::Context::TokenBudget.new(max_tokens: kept_tokens.to_i32)
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "latest input #{secret}",
      memory: [Sebas::Context::MemoryEntryView.new("mem-1", "fact", "memory body")],
      model: Sebas::Context::ModelContext.new("fake", "chat", 8192),
      budget: budget,
      mandatory_segments: [Sebas::Context::MandatorySegment.new("system", "host system block", message_id: "seg-system")],
      react_messages: [cbud_msg("assistant", "react tool step", "react-1", mandatory: true)],
    )
    plugin_output = Sebas::Context::ContextBuilderOutput.new(
      messages,
      ["mem-1"],
      Sebas::Context::ContextDiagnostics.new(
        budget_tokens: 999_999,
        estimated_tokens: 1,
        warnings: ["warning says #{secret}"],
        metadata: {"authorization" => "Bearer #{secret}", "window" => secret},
      ),
    )
    normalized = Sebas::Context::HostBudget.finalize!(input, plugin_output)
    Sebas::Context.validate_context_output!(input, normalized)

    diag = normalized.diagnostics
    diag.budget_tokens.should eq(kept_tokens.to_i32)
    if estimated = diag.estimated_tokens
      estimated.should be > 1
      estimated.should be <= budget.available_tokens
    end
    diag.advisory_tokens.should eq(1)
    diag.truncated?.should be_true
    trunc = diag.truncation
    trunc.should_not be_nil
    if range = trunc
      range.dropped_messages.should eq(2)
      range.dropped_message_ids.should eq(["h1", "h2"])
      range.reason.should eq("budget")
      range.dropped_tokens.should eq(Sebas::Context::TokenEstimate.estimate_messages(history[0, 2]))
    end
    diag.warnings.should eq([Sebas::Context::HostBudget::ADVISORY_WARNING])
    diag.metadata.should be_empty
    normalized.messages.map(&.message_id).should eq(["seg-system", "h3", "current_input", "react-1"])
    normalized.referenced_memory_ids.should eq(["mem-1"])

    diagnostics_text = "#{diag.inspect}\n#{diag.warnings.join}\n#{diag.metadata.inspect}"
    diagnostics_text.should_not contain(secret)
    audit = Sebas::Context::HostBudget.audit(normalized)
    audit_json = audit.to_json
    audit_json.should_not contain(secret)
    audit_json.should_not contain("host system block")
    audit["budget_tokens"].as_i64.should eq(kept_tokens)
    if estimated = diag.estimated_tokens
      audit["estimated_tokens"].as_i64.should eq(estimated.to_i64)
    end
    audit["advisory_tokens"].as_i64.should eq(1_i64)
    audit["truncated"].as_bool.should be_true
    audit["referenced_memory_ids"].as_a.map(&.as_s).should eq(["mem-1"])
  end

  it "E5 插件高估/伪造截断与宿主权威：宿主重算后不过度截断且忽略虚假 truncated" do
    mandatory = cbud_msg("system", "host system", "seg-system", mandatory: true, segment: "system")
    current = cbud_msg("user", "latest input", "current_input")
    react = cbud_msg("assistant", "react step", "react-1", mandatory: true)
    history = [cbud_msg("user", "history one", "h1")]
    messages = [mandatory] + history + [current, react]
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "latest input",
      budget: Sebas::Context::TokenBudget.new(max_tokens: 100),
      mandatory_segments: [Sebas::Context::MandatorySegment.new("system", "host system", message_id: "seg-system")],
      react_messages: [react],
    )
    plugin_output = Sebas::Context::ContextBuilderOutput.new(
      messages,
      [] of String,
      Sebas::Context::ContextDiagnostics.new(
        budget_tokens: 1,
        estimated_tokens: 999_999,
        truncated: true,
        truncation: Sebas::Context::TruncationRange.new(dropped_messages: 99, reason: "forged"),
      ),
    )
    normalized = Sebas::Context::HostBudget.finalize!(input, plugin_output)
    Sebas::Context.validate_context_output!(input, normalized)
    normalized.messages.size.should eq(4)
    normalized.diagnostics.budget_tokens.should eq(100)
    normalized.diagnostics.estimated_tokens.should eq(
      Sebas::Context::TokenEstimate.estimate_messages(messages).to_i32)
    normalized.diagnostics.advisory_tokens.should eq(999_999)
    normalized.diagnostics.truncated?.should be_false
    normalized.diagnostics.truncation.should be_nil
    normalized.diagnostics.warnings.should eq([Sebas::Context::HostBudget::ADVISORY_WARNING])
  end

  it "E5 超预算拒绝/allow_truncate=false/记忆引用越界 fail-closed，且错误消息不含正文" do
    secret = "SECRET-PROMPT-BODY-456"
    mandatory = cbud_msg("system", "mandatory #{secret}", "seg-system", mandatory: true, segment: "system")
    react = cbud_msg("assistant", "react #{secret}", "react-1", mandatory: true)
    optional = cbud_msg("user", "optional history", "h1")
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "current",
      budget: Sebas::Context::TokenBudget.new(max_tokens: 2),
      mandatory_segments: [Sebas::Context::MandatorySegment.new("system", "mandatory #{secret}", message_id: "seg-system")],
      react_messages: [react],
    )
    too_big = Sebas::Context::ContextBuilderOutput.new(
      [mandatory, optional, react],
      [] of String,
      Sebas::Context::ContextDiagnostics.new(budget_tokens: 2, estimated_tokens: 0),
    )
    err = expect_raises(Sebas::Context::ContractError) { Sebas::Context::HostBudget.finalize!(input, too_big) }
    err.code.should eq("budget_exceeded")
    err.message.to_s.should contain("context exceeds host token budget")
    err.message.to_s.should_not contain(secret)
  end

  it "E5 allow_truncate=false 拒绝可选截断；越界记忆引用与缺宿主段按权威错误拒绝" do
    secret = "SECRET-INFO-789"
    mandatory = cbud_msg("system", "system #{secret}", "seg-system", mandatory: true, segment: "system")
    optional = cbud_msg("user", "optional #{secret}", "h1")
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "",
      budget: Sebas::Context::TokenBudget.new(max_tokens: 3),
      mandatory_segments: [Sebas::Context::MandatorySegment.new("system", "system #{secret}", message_id: "seg-system")],
    )
    output = Sebas::Context::ContextBuilderOutput.new(
      [mandatory, optional],
      ["mem-ghost"],
      Sebas::Context::ContextDiagnostics.new(budget_tokens: 3, estimated_tokens: 3),
    )
    mem_err = expect_raises(Sebas::Context::ContractError) { Sebas::Context::HostBudget.finalize!(input, output) }
    mem_err.code.should eq("authority_violation")
    mem_err.message.to_s.should_not contain(secret)

    bad_ref = Sebas::Context::ContextBuilderOutput.new(
      [mandatory, optional],
      [] of String,
      Sebas::Context::ContextDiagnostics.new(budget_tokens: 3, estimated_tokens: 3),
    )
    # 预算内可丢弃 optional，但 allow_truncate=false 必须拒绝
    err = expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::HostBudget.finalize!(input, bad_ref, allow_truncate: false)
    end
    err.code.should eq("budget_exceeded")
    err.message.to_s.should_not contain(secret)

    missing_mandatory = Sebas::Context::ContextBuilderOutput.new(
      [optional],
      [] of String,
      Sebas::Context::ContextDiagnostics.new(budget_tokens: 3, estimated_tokens: 1),
    )
    missing_err = expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::HostBudget.finalize!(input, missing_mandatory)
    end
    missing_err.code.should eq("authority_violation")
  end

  it "E5 预算 0 不设显式上限；窗口截断与预算截断合并为可审计范围" do
    history = (1..6).map do |i|
      Sebas::Context::TranscriptMessage.new("h#{i}", i.odd? ? "user" : "assistant", "history-#{i}")
    end
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "",
      history: history,
      budget: Sebas::Context::TokenBudget.new(max_tokens: 0),
    )
    unlimited = Sebas::Context::BuiltinContextBuilder.new(window: 4).build(input)
    unlimited.messages.size.should eq(4)
    unlimited.diagnostics.budget_tokens.should eq(0)
    unlimited.diagnostics.truncation.try(&.reason).should eq("window")
    unlimited.diagnostics.truncation.try(&.dropped_messages).should eq(2)

    needed = Sebas::Context::TokenEstimate.estimate_messages(
      unlimited.messages.last(2).map { |message| Sebas::Context::ContextMessage.new(message.role, message.content) })
    tight_input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "",
      history: history,
      budget: Sebas::Context::TokenBudget.new(max_tokens: needed.to_i32),
    )
    combined = Sebas::Context::BuiltinContextBuilder.new(window: 4).build(tight_input)
    combined.diagnostics.truncated?.should be_true
    range = combined.diagnostics.truncation
    range.should_not be_nil
    if r = range
      r.reason.should eq("window+budget")
      r.window_limit.should eq(4)
      r.dropped_messages.should eq(4)
      r.dropped_message_ids.should eq(["h1", "h2", "h3", "h4"])
      if dropped_tokens = r.dropped_tokens
        dropped_tokens.should be > 0
      end
    end
    combined_estimated = combined.diagnostics.estimated_tokens
    combined_estimated.should_not be_nil
    if estimate = combined_estimated
      estimate.should be <= needed.to_i32
    end
  end

  it "E5 诊断校验：负估算/负 advisory/截断缺范围按契约错误拒绝" do
    diag = Sebas::Context::ContextDiagnostics.new(advisory_tokens: -1)
    err = expect_raises(Sebas::Context::ContractError) { diag.validate! }
    err.code.should eq("invalid_output")

    input = Sebas::Context::ContextBuilderInput.new(cbud_scope, "x")
    bad_output = Sebas::Context::ContextBuilderOutput.new(
      [cbud_msg("user", "x", "u1")],
      [] of String,
      Sebas::Context::ContextDiagnostics.new(truncated: true),
    )
    err2 = expect_raises(Sebas::Context::ContractError) do
      Sebas::Context::HostBudget.finalize!(input, bad_output)
    end
    err2.code.should eq("invalid_output")
  end

  it "E5 取数边界支持按预算扩窗（显式开启），默认仍保持 memory.window 尾部窗口" do
    history = (1..6).map do |i|
      Sebas::Context::TranscriptMessage.new("h#{i}", i.odd? ? "user" : "assistant", "history-#{i}")
    end
    all_tokens = Sebas::Context::TokenEstimate.estimate(history.map(&.content))
    input = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "",
      history: history,
      budget: Sebas::Context::TokenBudget.new(max_tokens: all_tokens.to_i32),
    )
    default_out = Sebas::Context::BuiltinContextBuilder.new(window: 2).build(input)
    default_out.messages.map(&.content).should eq(["history-5", "history-6"])
    default_out.diagnostics.truncation.try(&.reason).should eq("window")

    expanded = Sebas::Context::BuiltinContextBuilder.new(
      window: 2, expand_window: true).build(input)
    expanded.messages.map(&.content).should eq(
      ["history-1", "history-2", "history-3", "history-4", "history-5", "history-6"])
    expanded.diagnostics.truncated?.should be_false
    expanded.diagnostics.truncation.should be_nil

    tight = Sebas::Context::ContextBuilderInput.new(
      cbud_scope, "",
      history: history,
      budget: Sebas::Context::TokenBudget.new(max_tokens: 6),
    )
    tight_out = Sebas::Context::BuiltinContextBuilder.new(
      window: 2, expand_window: true).build(tight)
    tight_out.messages.size.should be < 4
    tight_out.diagnostics.truncated?.should be_true
    tight_out.diagnostics.truncation.try(&.reason).should eq("budget")
    tight_out.diagnostics.truncation.try(&.window_limit).should be_nil
  end
end
