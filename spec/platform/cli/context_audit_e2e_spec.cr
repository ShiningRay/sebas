require "spec"
require "file_utils"
require "json"
require "./context_wiring_support"

# WP4 Gateway 端到端：每轮规范化上下文审计入库、重放零 builder 调用、篡改 fail-closed。
describe "Gateway 上下文审计与重放（M12.7-WP4 #1157 E11）" do
  it "turn 成功路径落审计快照并可零外部调用重放；篡改快照 fail-closed" do
    dir = gateway_tmp_dir("cwe-audit")
    plugins = cwe_plugin_root(dir)
    cwe_write_memory(dir)
    config = ::Sebas::Platform::Config::Loader.from_content(
      cwe_yaml(plugins), config_dir: dir)
    builder = CweCaptureBuilder.new
    provider = CweProvider.new(["audit reply"])
    smtp = FakeSmtpServer.new
    smtp.serve
    gateway = cwe_gateway(config, dir, provider, smtp)
    gateway.context_builder_resolver = ->(plugin_id : String) {
      ::Sebas::Context::BuilderSnapshot.plugin(plugin_id, builder, "1.0.0")
    }
    peer = "audit@example.com"
    session = ::Sebas::Agents.session_key("main", "test-acc", "email", peer)
    turn_id = "turn:cwe-audit-1"
    begin
      cwe_send(gateway, peer, "cwe-audit-1", "audit body marker")
      provider.seen.size.should eq(1)
      audits = gateway.store.context_turn_audits(session, turn_id)
      audits.size.should eq(1)
      record = audits.first
      record.round.should eq(1)
      record.status.should eq("ok")
      record.used_builder_id.should eq("plugin:ctx-test")
      record.used_builder_version.should eq("1.0.0")
      record.model.should eq("fake/chat")
      (record.model_provider.nil? || record.model_provider == "").should be_true
      record.plugin_snapshot.should contain("ctx-test")
      record.plugin_snapshot.should contain("1.0.0")
      record.plugin_snapshot.should contain("builtin")
      record.token_estimate.should be > 0
      record.audit_json.should_not contain("audit body marker")
      record.audit_json.should_not contain("soul memory marker")
      record.message_refs.should_not contain("audit body marker")
      record.snapshot_json.should contain("audit body marker")
      JSON.parse(record.message_refs).as_a.should_not be_empty

      calls_before = builder.calls.size
      replayed = ::Sebas::Context::Replay.round(gateway.store, session, turn_id, 1)
      builder.calls.size.should eq(calls_before)
      replayed.ok?.should be_true
      replayed.round.should eq(1)
      replayed.messages.map { |message| {message.role, message.content} }.should eq(
        provider.seen.first.map { |message| {message.role, message.content} })
      ::Sebas::Context::Replay.messages(gateway.store, session, turn_id, 1).map do |message|
        {message.role, message.content}
      end.should eq(provider.seen.first.map { |message| {message.role, message.content} })
      builder.calls.size.should eq(calls_before)

      gateway.store.db.exec(
        "UPDATE context_turn_audits SET audit_json = ? " \
        "WHERE session_key = ? AND turn_id = ? AND round = 1",
        %({"event":"tampered"}), session, turn_id)
      ex = expect_raises(::Sebas::Context::ContractError) do
        ::Sebas::Context::Replay.round(gateway.store, session, turn_id, 1)
      end
      ex.code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)
      builder.calls.size.should eq(calls_before)
    ensure
      gateway.shutdown
      smtp.close
      FileUtils.rm_rf(dir)
    end
  end
end
