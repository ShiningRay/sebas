require "spec"
require "log/spec"
require "./context_compactor_support"

describe "SessionCompactor 运行时（M12.7-WP4 #1157 E10）" do
  it "builtin 适配保持旧 compactor 输入/摘要/计数口径，并把摘要元数据与审计入库" do
    ccr_env do |store, lifecycle, key|
      lifecycle.touch(key, "main")
      store.append_transcript(key, "user", "row1")
      store.append_transcript(key, "agent", "row2")
      open = store.open_topic_segment(key) || raise "open topic segment missing"
      legacy = CcrLegacyCompactor.new
      runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
      sealed = ::Sebas::Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
        legacy, key, open, 2_i64, ["row1", "row2"], source: "idle")
      sealed.should_not be_nil
      legacy.calls.should eq(1)
      legacy.transcripts.should eq([["row1", "row2"]])
      row = store.sealed_topic_segments(key, 5).first
      row.summary_text.should eq("builtin summary")
      row.summary_tokens.should eq(7)
      row.summary_version.should eq("builtin.v1")
      row.summary_hash.should eq(Digest::SHA256.hexdigest("builtin summary"))
      row.source_message_ids.should eq(["1", "2"])
      row.source_first_message_id.should eq("1")
      row.source_last_message_id.should eq("2")
      row.retained_messages.should eq(2)
      row.dropped_messages.should eq(0)
      row.first_retained_message_id.should eq("1")
      row.source_hash.to_s.size.should eq(64)
      row.compaction_audit_json.to_s.should contain("builtin.v1")
      row.compaction_audit_json.to_s.should_not contain("row1")
      audits = store.compaction_audits(key)
      audits.size.should eq(1)
      audits.first.status.should eq("success")
      audits.first.source.should eq("idle")
      audits.first.compactor_id.should eq("builtin")
      audits.first.plugin_id.should be_nil
      audits.first.summary_hash.should eq(row.summary_hash)
      audits.first.source_hash.should eq(row.source_hash)
      store.memo_get("compaction:#{open.segment_id}:2").should_not be_nil
      # 旧 LLMCompactor 版本标识保留提示词版本
      llm_version = ::Sebas::Context::BuiltinCompactor.default_summary_version(
        ::Sebas::Sessions::Compaction::LLMCompactor.new(->(_id : String) {
          raise "provider not used in version check"
        }))
      llm_version.should eq("llm_prompt_v1")
    end
  end

  it "插件压缩器经同一契约校验并接收入库；插件版本/来源/保留边界/顺序元数据可追溯" do
    ccr_env do |store, lifecycle, key|
      lifecycle.touch(key, "main")
      store.append_transcript(key, "user", "alpha")
      store.append_transcript(key, "agent", "beta")
      open = store.open_topic_segment(key) || raise "open topic segment missing"
      plugin = CcrPluginCompactor.new
      runtime = ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings,
        ::Sebas::Context::CompactorSnapshot.plugin("plug", plugin, "1.0.0"),
        nil, nil, store)
      runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
      sealed = ::Sebas::Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
        nil, key, open, 2_i64, ["alpha", "beta"], source: "plugin", runtime: runtime)
      sealed.should_not be_nil
      plugin.calls.should eq(1)
      row = store.sealed_topic_segments(key, 5).first
      row.summary_text.should eq("plugin summary")
      row.summary_version.should eq("plugin.v1")
      row.source_message_ids.should eq(["1", "2"])
      row.dropped_messages.should eq(2)
      row.retained_messages.should eq(0)
      audit = store.compaction_audits(key).first
      audit.status.should eq("success")
      audit.compactor_id.should eq("plugin:plug")
      audit.plugin_id.should eq("plug")
      audit.plugin_version.should eq("1.0.0")
      audit.summary_version.should eq("plugin.v1")
      audit.summary_hash.should eq(Digest::SHA256.hexdigest("plugin summary"))
    end
  end

  it "插件非法输出全部 fail-closed：空摘要/超长/空版本/越界来源/保留边界/预算/来源 hash/插件身份" do
    key = "agent:main:acc:email:ccr@example.com"
    task = ccr_task(key)
    snapshot = ->(plugin : CcrPluginCompactor) {
      ::Sebas::Context::CompactorSnapshot.plugin("plug", plugin, "1.0.0")
    }
    run = ->(plugin : CcrPluginCompactor, budget : Int32) {
      ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings(budget: budget), snapshot.call(plugin)).run(
        ccr_input(key, ["1", "2"], ["alpha", "beta"], budget), task)
    }

    plugin = CcrPluginCompactor.new
    plugin.summary = "  "
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_INVALID_OUTPUT)

    plugin = CcrPluginCompactor.new
    plugin.summary = "x" * (::Sebas::Context::MAX_COMPACTION_SUMMARY_CHARS + 1)
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_INVALID_OUTPUT)

    plugin = CcrPluginCompactor.new
    plugin.summary_version = ""
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_INVALID_OUTPUT)

    plugin = CcrPluginCompactor.new
    plugin.source_ids = ["1", "ghost"]
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)

    plugin = CcrPluginCompactor.new
    plugin.retained = 2
    plugin.dropped = 2
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_INVALID_OUTPUT)

    plugin = CcrPluginCompactor.new
    plugin.first_retained = "ghost"
    plugin.retained = 1
    plugin.dropped = 1
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)

    plugin = CcrPluginCompactor.new
    plugin.estimated_tokens = 0
    plugin.summary = "long summary content"
    run.call(plugin, 1).error_code.should eq(::Sebas::Context::ERROR_BUDGET_EXCEEDED)

    plugin = CcrPluginCompactor.new
    plugin.source_hash = "wrong-source-hash"
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_SOURCE_MISMATCH)

    plugin = CcrPluginCompactor.new
    plugin.plugin_id = "evil"
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_AUTHORITY_VIOLATION)

    plugin = CcrPluginCompactor.new
    plugin.plugin_version = "9.9.9"
    run.call(plugin, 0).error_code.should eq(::Sebas::Context::ERROR_AUTHORITY_VIOLATION)
  end

  it "插件异常/超时默认 fail-closed：不落段、结构化失败审计入库且日志不含正文" do
    ccr_env do |store, _lifecycle, key|
      body_marker = "BODY_MARKER_ccr_1"
      input = ccr_input(key, ["1", "2"], [body_marker, "beta"])
      raising = CcrPluginCompactor.new
      raising.fail_message = "plugin exploded"
      runtime = ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings,
        ::Sebas::Context::CompactorSnapshot.plugin("plug", raising, "1.0.0"),
        nil, nil, store)
      outcome = nil.as(::Sebas::Context::CompactionOutcome?)
      ::Log.capture("sebas.agents.context.compaction", :error) do |logs|
        failure = runtime.run(input, ccr_task(key))
        outcome = failure
        failure.ok?.should be_false
        failure.error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
        logs.check(:error, /audit: compaction failure/)
        logs.entry.message.should contain(::Sebas::Context::ERROR_COMPACTION_FAILED)
        logs.entry.message.should_not contain(body_marker)
      end
      failing = outcome || raise "compaction outcome missing"
      failing.error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
      audits = store.compaction_audits(key)
      audits.size.should eq(1)
      audits.first.status.should eq("failed")
      audits.first.fallback_used.should be_false
      audits.first.error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
      audits.first.audit_json.should_not contain(body_marker)
      store.sealed_topic_segments(key, 5).should be_empty

      blocker = ::Channel(Nil).new(1)
      release = ::Channel(Nil).new(1)
      slow = CcrPluginCompactor.new
      slow.block = blocker
      slow_runtime = ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings,
        ::Sebas::Context::CompactorSnapshot.plugin("plug", slow, "1.0.0"),
        nil, 30.milliseconds, store)
      timed = slow_runtime.run(input, ccr_task(key, "seg-timeout", 2_i64))
      timed.ok?.should be_false
      timed.error_code.should eq(::Sebas::Context::ERROR_COMPACTION_TIMEOUT)
      slow.started.receive
      release.send(nil)
      audits = store.compaction_audits(key)
      audits.any?(&.error_code.==(::Sebas::Context::ERROR_COMPACTION_TIMEOUT)).should be_true
      audits.last.audit_json.should_not contain(body_marker)
    end
  end

  it "on_error=builtin 仅一次有界回退：回退可见（状态/响应/日志）、不再调用插件；回退失败仍 fail-closed" do
    ccr_env do |store, _lifecycle, key|
      marker = "FALLBACK_BODY_MARKER"
      input = ccr_input(key, ["1", "2"], [marker, "beta"])
      plugin = CcrPluginCompactor.new
      plugin.fail_message = "plugin down"
      legacy = CcrLegacyCompactor.new("fallback builtin summary", 6, 0)
      runtime = ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings(on_error: ::Sebas::Context::ON_ERROR_BUILTIN),
        ::Sebas::Context::CompactorSnapshot.plugin("plug", plugin, "1.0.0"),
        ::Sebas::Context::BuiltinCompactor.new(legacy), nil, store)
      outcome = nil.as(::Sebas::Context::CompactionOutcome?)
      ::Log.capture("sebas.agents.context.compaction", :warn) do |logs|
        fallback = runtime.run(input, ccr_task(key))
        outcome = fallback
        fallback.ok?.should be_true
        fallback.fallback_used?.should be_true
        fallback.primary_error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
        fallback.status.should eq("fallback")
        fallback.summary.should eq("fallback builtin summary")
        audit_record = fallback.audit_record || raise "fallback audit record missing"
        audit_record.status.should eq("fallback")
        audit_record.fallback_used.should be_true
        audit_record.primary_error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
        logs.check(:warn, /audit: compaction fallback/)
        logs.entry.message.should_not contain(marker)
      end
      fallback_result = outcome || raise "fallback outcome missing"
      fallback_result.ok?.should be_true
      plugin.calls.should eq(1)
      legacy.calls.should eq(1)
      store.compaction_audits(key).should be_empty

      legacy_fail = CcrLegacyCompactor.new
      legacy_fail.fail_message = "builtin down"
      both_fail = ::Sebas::Context::CompactionRuntime.new(
        ccr_plugin_settings(on_error: ::Sebas::Context::ON_ERROR_BUILTIN),
        ::Sebas::Context::CompactorSnapshot.plugin("plug", plugin, "1.0.0"),
        ::Sebas::Context::BuiltinCompactor.new(legacy_fail), nil, store)
      failed = both_fail.run(input, ccr_task(key, "seg-fail", 2_i64))
      failed.ok?.should be_false
      failed.fallback_used?.should be_true
      failed.primary_error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
      failed.error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
      audited = store.compaction_audits(key)
      audited.size.should eq(1)
      audited.first.status.should eq("failed")
      audited.first.fallback_used.should be_true
      audited.first.primary_error_code.should eq(::Sebas::Context::ERROR_COMPACTION_FAILED)
    end
  end
end
