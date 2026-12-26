require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/agents/context/turn_audit"
require "../../src/platform/store/store"

# WP4 规范化上下文审计与重放（M12.7-WP4 #1157 E11）。

CTA_KEY = "agent:main:acc:email:audit@example.com"

class CtaBuilder < ::Sebas::Context::ContextBuilder
  getter calls = 0
  property stamp : String? = nil

  def build(input : ::Sebas::Context::ContextBuilderInput) : ::Sebas::Context::ContextBuilderOutput
    @calls += 1
    base = ::Sebas::Context::BuiltinContextBuilder.new(window: input.history_window || 50).build(input)
    messages = base.messages + [
      ::Sebas::Context::ContextMessage.new("system", "topic summary alpha",
        "topic-summary", ["h1"], false, nil),
    ]
    if marker = @stamp
      messages = messages + [::Sebas::Context::ContextMessage.new("system", marker, mandatory: false)]
    end
    ::Sebas::Context::ContextBuilderOutput.new(messages, base.referenced_memory_ids, base.diagnostics)
  end
end

def cta_runtime(builder : CtaBuilder, turn_id : String = "turn:audit1") : ::Sebas::Context::TurnRuntime
  scope = ::Sebas::Context::TrustedScope.new(CTA_KEY, "main", turn_id: turn_id)
  settings = ::Sebas::Context::Settings::Resolved.new("plugin:ctx", "builtin", "fail_closed", 0)
  host = [
    ::Sebas::Context::MandatorySegment.new("identity", "identity block", "system", "host:identity"),
    ::Sebas::Context::MandatorySegment.new("soul", "soul block", "system", "host:soul"),
    ::Sebas::Context::MandatorySegment.new("memory", "memory block", "system", "host:memory"),
    ::Sebas::Context::MandatorySegment.new("user", "user block", "system", "host:user"),
  ]
  mandatory = host
  history = ::Sebas::Context::TranscriptView.new([
    ::Sebas::Context::TranscriptMessage.new("h1", "user", "old one"),
    ::Sebas::Context::TranscriptMessage.new("h2", "assistant", "old two"),
  ])
  memory = ::Sebas::Context::MemoryView.new([
    ::Sebas::Context::MemoryEntryView.new("memory:soul", "soul", "soul block", source: "layer"),
  ])
  ::Sebas::Context::TurnRuntime.new(scope, settings,
    ::Sebas::Context::BuilderSnapshot.plugin("ctx", builder, "1.0.0"),
    mandatory, host, history, memory,
    ::Sebas::Context::ModelContext.new("fake", "chat"),
    ::Sebas::Context::TokenBudget.new(max_tokens: 0), 50, "latest question")
end

def cta_with_store(& : ::Sebas::Platform::Store::Store -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-cta-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  begin
    yield store
  ensure
    store.close
    FileUtils.rm_rf(dir)
  end
end

def cta_fixture(store : ::Sebas::Platform::Store::Store) \
   : Tuple(CtaBuilder, ::Sebas::Context::TurnRuntime, ::Sebas::Context::BuiltRound,
           ::Sebas::Platform::Store::ContextTurnAuditRecord)
    builder = CtaBuilder.new
    runtime = cta_runtime(builder)
    built = runtime.build_round([] of ::Sebas::Context::ContextMessage, 1)
    built.ok?.should be_true
    record = ::Sebas::Context::TurnAudit.record(store, runtime, built)
    {builder, runtime, built, record}
  end

def cta_restore(store : ::Sebas::Platform::Store::Store,
                record : ::Sebas::Platform::Store::ContextTurnAuditRecord) : Nil
  store.db.exec("UPDATE context_turn_audits SET snapshot_json = ?, snapshot_hash = ?, audit_json = ? " \
                "WHERE session_key = ? AND turn_id = ? AND round = ?",
    record.snapshot_json, record.snapshot_hash, record.audit_json,
    record.session_key, record.turn_id, record.round.to_i64)
end

def cta_expect_integrity_failure(store : ::Sebas::Platform::Store::Store) : Nil
  ex = expect_raises(::Sebas::Context::ContractError) do
    ::Sebas::Context::Replay.round(store, CTA_KEY, "turn:audit1", 1)
  end
  ex.code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)
end

describe "Context::TurnAudit 规范化审计与重放（M12.7-WP4 #1157 E11）" do
  it "按 turn/round 落规范化快照：消息引用/摘要 hash/插件版本快照/token 估算，审计视图不含正文" do
    cta_with_store do |store|
      builder, _runtime, built, record = cta_fixture(store)
      builder.calls.should eq(1)
      record.session_key.should eq(CTA_KEY)
      record.turn_id.should eq("turn:audit1")
      record.round.should eq(1)
      record.status.should eq("ok")
      record.builder_id.should eq("plugin:ctx")
      record.builder_version.should eq("1.0.0")
      record.used_builder_id.should eq("plugin:ctx")
      record.used_builder_version.should eq("1.0.0")
      record.fallback_used.should be_false
      record.model_provider.should eq("fake")
      record.model.should eq("chat")
      record.plugin_snapshot.should contain("plugin:ctx")
      record.plugin_snapshot.should contain("1.0.0")
      record.plugin_snapshot.should contain("builtin")
      record.plugin_snapshot.should contain("fail_closed")
      record.summary_hash.should eq(Digest::SHA256.hexdigest("topic summary alpha"))

      refs = JSON.parse(record.message_refs).as_a
      topic_ref = refs.find! { |ref| ref["message_id"]?.try(&.as_s?) == "topic-summary" }
      topic_ref["role"].as_s.should eq("system")
      topic_ref["content_hash"].as_s.should eq(Digest::SHA256.hexdigest("topic summary alpha"))
      topic_ref["source_message_ids"].as_a.map(&.as_s).should eq(["h1"])
      topic_ref["content_bytes"].as_i64.should eq("topic summary alpha".bytesize)
      summary_hashes = JSON.parse(record.summary_hashes).as_a
      summary_hashes.size.should eq(1)
      summary_hashes.first["content_hash"].as_s.should eq(record.summary_hash)

      expected_tokens = built.messages.sum do |message|
        ::Sebas::Context::TokenEstimate.estimate(message.content)
      end
      record.token_estimate.should eq(::Sebas::Context::TokenEstimate.clamp_int32(expected_tokens))
      record.budget_tokens.should eq(0)
      record.audit_json.should_not contain("latest question")
      record.audit_json.should_not contain("topic summary alpha")
      record.audit_json.should_not contain("old one")
      record.message_refs.should_not contain("latest question")
      record.message_refs.should_not contain("topic summary alpha")
      snapshot = JSON.parse(record.snapshot_json).as_h
      snapshot["messages"].as_a.any? { |message| message["content"]?.try(&.as_s?) == "latest question" }.should be_true
      snapshot["summary_hash"].as_s.should eq(record.summary_hash)
      snapshot["audit"]["event"].as_s.should eq("context_turn_audit")
      record.audit_json.should contain(record.snapshot_hash)
    end
  end

  it "重放只读快照：零 builder/检索/插件调用、消息等价、turn 多轮可重放、记录幂等与冲突拒绝" do
    cta_with_store do |store|
      builder, runtime, built, record = cta_fixture(store)
      calls_before = builder.calls
      replayed = ::Sebas::Context::Replay.round(store, CTA_KEY, "turn:audit1", 1)
      builder.calls.should eq(calls_before)
      replayed.ok?.should be_true
      replayed.round.should eq(1)
      replayed.used_builder.should eq("plugin:ctx")
      replayed.used_version.should eq("1.0.0")
      replayed.fallback_used?.should be_false
      replayed.messages.map { |message| {message.role, message.content} }.should eq(
        built.messages.map { |message| {message.role, message.content} })
      replayed.context_messages.map { |message| {message.role, message.content, message.message_id} }
        .should eq(built.context_messages.map { |message| {message.role, message.content, message.message_id} })
      ::Sebas::Context::Replay.messages(store, CTA_KEY, "turn:audit1", 1).map { |message| {message.role, message.content} }
        .should eq(built.messages.map { |message| {message.role, message.content} })
      ::Sebas::Context::Replay.turn(store, CTA_KEY, "turn:audit1").size.should eq(1)
      builder.calls.should eq(calls_before)
      replayed.audit["snapshot_hash"]?.try(&.as_s?).should eq(record.snapshot_hash)

      again = ::Sebas::Context::TurnAudit.record(store, runtime, built)
      again.created_at.should eq(record.created_at)
      store.context_turn_audits(CTA_KEY, "turn:audit1").size.should eq(1)

      other_builder = CtaBuilder.new
      other_builder.stamp = "conflicting context"
      other_built = cta_runtime(other_builder).build_round(
        [] of ::Sebas::Context::ContextMessage, 1)
      ex = expect_raises(::Sebas::Context::ContractError) do
        ::Sebas::Context::TurnAudit.record(store, cta_runtime(other_builder), other_built)
      end
      ex.code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)
      store.context_turn_audits(CTA_KEY, "turn:audit1").size.should eq(1)
      ::Sebas::Context::Replay.round(store, CTA_KEY, "turn:audit1", 1).ok?.should be_true

      missing = expect_raises(::Sebas::Context::ContractError) do
        ::Sebas::Context::Replay.round(store, CTA_KEY, "turn:missing", 1)
      end
      missing.code.should eq(::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE)
    end
  end

  it "篡改 snapshot_json/snapshot_hash/audit_json/provider 消息 hash/审计与快照不一致均 fail-closed" do
    cta_with_store do |store|
      builder, _runtime, _built, record = cta_fixture(store)
      calls_before = builder.calls

      store.db.exec("UPDATE context_turn_audits SET snapshot_json = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        record.snapshot_json + " ", CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      store.db.exec("UPDATE context_turn_audits SET snapshot_hash = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        "deadbeef", CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      audit = JSON.parse(record.audit_json).as_h
      audit["builder_id"] = JSON::Any.new("evil")
      store.db.exec("UPDATE context_turn_audits SET audit_json = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        audit.to_json, CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      extra = JSON.parse(record.audit_json).as_h
      extra["extra_metadata"] = JSON::Any.new("forged")
      store.db.exec("UPDATE context_turn_audits SET audit_json = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        extra.to_json, CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      payload = JSON.parse(record.snapshot_json).as_h
      payload["audit"].as_h["builder_id"] = JSON::Any.new("evil")
      forged_json = payload.to_json
      forged_hash = Digest::SHA256.hexdigest(forged_json)
      forged_audit = JSON.parse(record.audit_json).as_h
      forged_audit["snapshot_hash"] = JSON::Any.new(forged_hash)
      store.db.exec("UPDATE context_turn_audits SET snapshot_json = ?, snapshot_hash = ?, audit_json = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        forged_json, forged_hash, forged_audit.to_json, CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      payload = JSON.parse(record.snapshot_json).as_h
      payload["messages"].as_a[0].as_h["content"] = JSON::Any.new("forged content")
      forged_json = payload.to_json
      forged_hash = Digest::SHA256.hexdigest(forged_json)
      forged_audit = JSON.parse(record.audit_json).as_h
      forged_audit["snapshot_hash"] = JSON::Any.new(forged_hash)
      store.db.exec("UPDATE context_turn_audits SET snapshot_json = ?, snapshot_hash = ?, audit_json = ? " \
                    "WHERE session_key = ? AND turn_id = ? AND round = 1",
        forged_json, forged_hash, forged_audit.to_json, CTA_KEY, "turn:audit1")
      cta_expect_integrity_failure(store)
      cta_restore(store, record)

      builder.calls.should eq(calls_before)
      ::Sebas::Context::Replay.round(store, CTA_KEY, "turn:audit1", 1).ok?.should be_true
      builder.calls.should eq(calls_before)
    end
  end
end
