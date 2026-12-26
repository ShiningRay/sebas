require "spec"
require "../../src/agents/context_contract"
require "../../src/plugins/context_contract"

# M12.7-WP1 #1154（契约 §4–§5 / §11 E1）：ContextBuilder 与 SessionCompactor
# 契约类型、稳定错误码、宿主权威不可删段/只读视图与输出校验。

module ContextContractSpec
  class GoodBuilder < Sebas::Context::ContextBuilder
    def build(input : Sebas::Context::ContextBuilderInput) : Sebas::Context::ContextBuilderOutput
      messages = [] of Sebas::Context::ContextMessage
      input.mandatory_segments.each do |segment|
        messages << Sebas::Context::ContextMessage.new(
          segment.role, segment.content, mandatory: true, segment: segment.kind)
      end
      messages << Sebas::Context::ContextMessage.new("user", input.current_input)
      input.react_messages.each { |message| messages << message }
      diagnostics = Sebas::Context::ContextDiagnostics.new(
        budget_tokens: input.budget.max_tokens,
        estimated_tokens: 10,
        truncated: true,
        truncation: Sebas::Context::TruncationRange.new(dropped_messages: 1, reason: "budget"),
      )
      Sebas::Context::ContextBuilderOutput.new(
        messages, ["m1"], diagnostics)
    end
  end

  class GoodCompactor < Sebas::Context::SessionCompactor
    def compact(input : Sebas::Context::SessionCompactorInput) : Sebas::Context::SessionCompactorOutput
      ids = input.source_message_ids
      Sebas::Context::SessionCompactorOutput.new(
        "summary",
        Sebas::Context::RetentionBoundary.new(first_retained_message_id: ids.last?, retained_messages: 1, dropped_messages: 1),
        ids,
        Sebas::Context::CompactionAudit.new("sum-v1", "ctx-plugin", "1.0.0", 20),
      )
    end
  end

  def self.input(budget = 100)
    scope = Sebas::Context::TrustedScope.new("agent:main:local:tui:operator", "main",
      account_id: "local", turn_id: "turn-1")
    history = Sebas::Context::TranscriptView.new([
      Sebas::Context::TranscriptMessage.new("h1", "user", "older question"),
      Sebas::Context::TranscriptMessage.new("h2", "assistant", "older answer"),
    ])
    memory = Sebas::Context::MemoryView.new([
      Sebas::Context::MemoryEntryView.new("m1", "fact", "uses PostgreSQL", tags: ["db"]),
      Sebas::Context::MemoryEntryView.new("m2", "preference", "concise answers"),
    ])
    mandatory = [
      Sebas::Context::MandatorySegment.new("system", "You are Sebas."),
      Sebas::Context::MandatorySegment.new("identity", "agent=main", role: "system"),
    ]
    react = [Sebas::Context::ContextMessage.new("assistant", "tool call step", mandatory: true)]
    Sebas::Context::ContextBuilderInput.new(
      scope, "current question",
      history: history, memory: memory,
      model: Sebas::Context::ModelContext.new("fake", "chat", 8192),
      budget: Sebas::Context::TokenBudget.new(budget),
      mandatory_segments: mandatory, react_messages: react, round: 2)
  end

  def self.output(input : Sebas::Context::ContextBuilderInput) : Sebas::Context::ContextBuilderOutput
    GoodBuilder.new.build(input)
  end

  def self.compactor_output(input : Sebas::Context::SessionCompactorInput) : Sebas::Context::SessionCompactorOutput
    GoodCompactor.new.compact(input)
  end

  def self.compactor_input(budget = 100) : Sebas::Context::SessionCompactorInput
    msgs = [
      Sebas::Context::TranscriptMessage.new("m1", "user", "one"),
      Sebas::Context::TranscriptMessage.new("m2", "assistant", "two"),
    ]
    Sebas::Context::SessionCompactorInput.new(
      Sebas::Context::MessageRange.new(msgs),
      Sebas::Context::TokenBudget.new(budget),
      Sebas::Context::TrustedScope.new("agent:main:local:tui:operator", "main"),
    )
  end
end

describe "ContextBuilder / SessionCompactor 契约（M12.7-WP1 #1154 E1）" do
  it "E1 契约类型与命名空间别名落地；输入只读视图返回副本、不可删段闭集校验" do
    Sebas::Agents::ContextBuilder.should eq(Sebas::Context::ContextBuilder)
    Sebas::Agents::SessionCompactor.should eq(Sebas::Context::SessionCompactor)
    Sebas::Plugins::ContextBuilder.should eq(Sebas::Context::ContextBuilder)
    Sebas::Context::ERROR_CODES.should contain("authority_violation")
    Sebas::Context::ERROR_CODES.should contain("budget_exceeded")
    Sebas::Context::ERROR_CODES.should contain("source_mismatch")

    history_messages = [Sebas::Context::TranscriptMessage.new("h1", "user", "hello")]
    view = Sebas::Context::TranscriptView.new(history_messages)
    history_messages << Sebas::Context::TranscriptMessage.new("h2", "user", "late")
    view.size.should eq(1)
    view.messages << Sebas::Context::TranscriptMessage.new("x", "user", "mutated copy")
    view.size.should eq(1)

    entries = [Sebas::Context::MemoryEntryView.new("m1", "fact", "body")]
    memory = Sebas::Context::MemoryView.new(entries)
    entries.clear
    memory.size.should eq(1)
    memory.ids.should eq(["m1"])
    memory.find("m1").try(&.content).should eq("body")
    memory.entries.clear
    memory.size.should eq(1)

    input = ContextContractSpec.input
    input.mandatory_segments.clear
    input.mandatory_segments.size.should eq(2)
    input.react_messages.clear
    input.react_messages.size.should eq(1)
    input.scope.session_key.should eq("agent:main:local:tui:operator")
    input.trusted_scope.agent_id.should eq("main")
    input.token_budget.max_tokens.should eq(100)
    input.model_context.context_window.should eq(8192)

    bad_segment = Sebas::Context::MandatorySegment.new("provider_override", "x")
    ex = expect_raises(Sebas::Context::ContractError) { bad_segment.validate! }
    ex.code.should eq(Sebas::Context::ERROR_INVALID_INPUT)

    empty_scope = Sebas::Context::TrustedScope.new("", "main")
    ex2 = expect_raises(Sebas::Context::ContractError) { Sebas::Context::ContextBuilderInput.new(empty_scope, "hi").validate! }
    ex2.code.should eq(Sebas::Context::ERROR_INVALID_SCOPE)
  end

  it "E1 宿主权威不可删段/ReAct 不可删、记忆引用受控、预算与截断诊断校验" do
    input = ContextContractSpec.input
    builder = ContextContractSpec::GoodBuilder.new
    output = builder.build(input)
    builder.validate_output!(input, output)
    output.messages.first.segment.should eq("system")
    output.referenced_memory_ids.should eq(["m1"])
    output.diagnostics.estimated_tokens.should eq(10)
    output.diagnostics.truncation.try(&.dropped_messages).should eq(1)

    # 删除宿主 mandatory 段 → authority_violation
    missing_mandatory = Sebas::Context::ContextBuilderOutput.new(
      output.messages[1..],
      ["m1"],
      output.diagnostics,
    )
    ex1 = expect_raises(Sebas::Context::ContractError) { builder.validate_output!(input, missing_mandatory) }
    ex1.code.should eq("authority_violation")

    # 改写宿主 mandatory 内容 → authority_violation
    tampered = output.messages.dup
    tampered[0] = Sebas::Context::ContextMessage.new("system", "You are replaced.")
    ex2 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(tampered, ["m1"], output.diagnostics))
    end
    ex2.code.should eq("authority_violation")

    # 删除 ReAct 中间消息 → authority_violation
    no_react = output.messages.reject { |message| message.content == "tool call step" }
    ex3 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(no_react, ["m1"], output.diagnostics))
    end
    ex3.code.should eq("authority_violation")

    # 引用只读记忆视图之外的标识 → authority_violation
    ex4 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(output.messages, ["ghost-memory"], output.diagnostics))
    end
    ex4.code.should eq("authority_violation")

    # 插件诊断篡改宿主预算 → authority_violation
    forged_diag = Sebas::Context::ContextDiagnostics.new(budget_tokens: 9999, estimated_tokens: 10)
    ex5 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(output.messages, ["m1"], forged_diag))
    end
    ex5.code.should eq("authority_violation")

    # 估算超预算 → budget_exceeded
    over_diag = Sebas::Context::ContextDiagnostics.new(budget_tokens: 100, estimated_tokens: 101)
    ex6 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(output.messages, ["m1"], over_diag))
    end
    ex6.code.should eq("budget_exceeded")

    # 标记截断却无截断范围 → invalid_output
    bad_diag = Sebas::Context::ContextDiagnostics.new(budget_tokens: 100, estimated_tokens: 10, truncated: true)
    ex7 = expect_raises(Sebas::Context::ContractError) do
      builder.validate_output!(input, Sebas::Context::ContextBuilderOutput.new(output.messages, ["m1"], bad_diag))
    end
    ex7.code.should eq("invalid_output")

    # 非法 role → invalid_input
    bad_role = Sebas::Context::ContextMessage.new("administrator", "x")
    ex8 = expect_raises(Sebas::Context::ContractError) { bad_role.validate! }
    ex8.code.should eq("invalid_input")
  end

  it "E1 SessionCompactor 输入不可变范围、摘要/保留边界/来源/审计校验与错误码" do
    input = ContextContractSpec.compactor_input
    compactor = ContextContractSpec::GoodCompactor.new
    output = compactor.compact(input)
    compactor.validate_output!(input, output)
    output.summary.should eq("summary")
    output.summary_version.should eq("sum-v1")
    output.retention_boundary.first_retained_message_id.should eq("m2")
    output.audit_metadata.plugin_id.should eq("ctx-plugin")
    output.source_message_ids.should eq(["m1", "m2"])

    # 范围不可变：外部修改入参数组与 getter 副本不影响内部
    raw = [Sebas::Context::TranscriptMessage.new("m1", "user", "one")]
    range = Sebas::Context::MessageRange.new(raw)
    raw << Sebas::Context::TranscriptMessage.new("m2", "assistant", "two")
    range.size.should eq(1)
    range.messages << Sebas::Context::TranscriptMessage.new("m3", "assistant", "three")
    range.size.should eq(1)
    range.source_message_ids.should eq(["m1"])

    # 伪造/越界来源标识 → source_mismatch
    ex1 = expect_raises(Sebas::Context::ContractError) do
      compactor.validate_output!(input, Sebas::Context::SessionCompactorOutput.new(
        "summary",
        output.retention_boundary,
        ["m1", "ghost"],
        output.audit,
      ))
    end
    ex1.code.should eq("source_mismatch")

    # 摘要为空 → invalid_output
    ex2 = expect_raises(Sebas::Context::ContractError) do
      compactor.validate_output!(input, Sebas::Context::SessionCompactorOutput.new(
        " ",
        output.retention_boundary,
        output.source_message_ids,
        output.audit,
      ))
    end
    ex2.code.should eq("invalid_output")

    # 摘要版本为空 → invalid_output
    ex3 = expect_raises(Sebas::Context::ContractError) do
      compactor.validate_output!(input, Sebas::Context::SessionCompactorOutput.new(
        "summary",
        output.retention_boundary,
        output.source_message_ids,
        Sebas::Context::CompactionAudit.new(""),
      ))
    end
    ex3.code.should eq("invalid_output")

    # 保留边界计数越界 → invalid_output
    ex4 = expect_raises(Sebas::Context::ContractError) do
      compactor.validate_output!(input, Sebas::Context::SessionCompactorOutput.new(
        "summary",
        Sebas::Context::RetentionBoundary.new(retained_messages: 2, dropped_messages: 2),
        output.source_message_ids,
        output.audit,
      ))
    end
    ex4.code.should eq("invalid_output")

    # 审计估算超预算 → budget_exceeded
    ex5 = expect_raises(Sebas::Context::ContractError) do
      compactor.validate_output!(input, Sebas::Context::SessionCompactorOutput.new(
        "summary",
        output.retention_boundary,
        output.source_message_ids,
        Sebas::Context::CompactionAudit.new("sum-v1", estimated_tokens: 101),
      ))
    end
    ex5.code.should eq("budget_exceeded")

    # 范围来源 id 不在消息范围 → invalid_input
    bad_range = Sebas::Context::MessageRange.new(
      [Sebas::Context::TranscriptMessage.new("m1", "user", "one")], ["m9"])
    ex6 = expect_raises(Sebas::Context::ContractError) { bad_range.validate! }
    ex6.code.should eq("invalid_input")
  end
end
