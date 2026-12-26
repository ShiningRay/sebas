require "spec"
require "file_utils"
require "json"
require "./context_compactor_support"
require "../../../src/platform/config/loader"

describe "SessionCompactor 摘要版本链与配置解析（M12.7-WP4 #1157 E10/E12）" do
  it "反复压缩：前序 summary_hash 链、来源范围/ids、memo 幂等与已封段不覆盖" do
    ccr_env do |store, lifecycle, key|
      lifecycle.touch(key, "main")
      store.append_transcript(key, "user", "row1")
      store.append_transcript(key, "agent", "row2")
      open1 = store.open_topic_segment(key) || raise "first topic segment missing"
      legacy1 = CcrLegacyCompactor.new("first summary", 5, 0)
      runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
      ::Sebas::Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
        legacy1, key, open1, 2_i64, ["row1", "row2"], source: "idle").should_not be_nil

      store.append_transcript(key, "user", "row3")
      store.append_transcript(key, "agent", "row4")
      open2 = store.ensure_open_topic_segment(key) || raise "second topic segment missing"
      legacy2 = CcrLegacyCompactor.new("second summary", 6, 0)
      ::Sebas::Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
        legacy2, key, open2, 4_i64, ["row3", "row4"], source: "idle").should_not be_nil

      rows = store.sealed_topic_segments(key, 5)
      rows.size.should eq(2)
      first = rows.find! { |row| row.segment_id == open1.segment_id }
      second = rows.find! { |row| row.segment_id == open2.segment_id }
      first.previous_summary_hash.should be_nil
      second.previous_summary_hash.should eq(first.summary_hash)
      second.summary_hash.should eq(Digest::SHA256.hexdigest("second summary"))
      second.summary_version.should eq("builtin.v1")
      second.source_message_ids.should eq(["3", "4"])
      second.source_first_message_id.should eq("3")
      second.source_last_message_id.should eq("4")
      second.source_hash.should_not eq(first.source_hash)
      store.memo_get("compaction:#{open1.segment_id}:2").should_not be_nil
      store.memo_get("compaction:#{open2.segment_id}:4").should_not be_nil

      audits = store.compaction_audits(key)
      audits.size.should eq(2)
      audits.map(&.status).should eq(["success", "success"])
      audits.map(&.summary_version).should eq(["builtin.v1", "builtin.v1"])
      audits[1].previous_summary_hash.should eq(first.summary_hash)
      audits[1].source_message_ids.should eq(%(["3","4"]))

      # 已封段快照重放：SealConflict，不重复调压缩器、不覆盖已有摘要
      expect_raises(::Sebas::Sessions::Compaction::SegmentSealer::SealConflict) do
        ::Sebas::Sessions::Compaction::SegmentSealer.seal(store, lifecycle, runner,
          legacy1, key, open1, 2_i64, ["row1", "row2"], source: "idle")
      end
      legacy1.calls.should eq(1)
      store.sealed_topic_segments(key, 5).size.should eq(2)
      store.sealed_topic_segments(key, 5).find! { |row| row.segment_id == open1.segment_id }
        .summary_text.should eq("first summary")
    end
  end

  it "配置解析 builtin/plugin 选择与 resolver seam：fail_closed 拒绝、on_error=builtin 有界回退" do
    dir = Path[Dir.tempdir, "sebas-ccr-config-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    plugin_dir = dir / "plugins" / "plug-compactor"
    FileUtils.mkdir_p(plugin_dir)
    File.write(plugin_dir / "manifest.json", %({"schema_version":1,"id":"plug-compactor","version":"1.2.3","api_version":"1","provides":["session.compactor"],"capabilities":[]}))
    File.write(plugin_dir / "plugin.rb", "puts 'ok'\n")
    store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    key = "agent:main:acc:email:cfg@example.com"
    begin
      plugin_root = dir / "plugins"
      builtin_yaml = "plugins:\n  dir: #{plugin_root.to_s.to_json}\nagents:\n  main:\n    model: fake/chat\n"
      builtin_config = ::Sebas::Platform::Config::Loader.from_content(builtin_yaml, config_dir: dir)
      legacy = CcrLegacyCompactor.new("configured builtin", 4, 0)
      input = ccr_input(key, ["1", "2"], ["alpha", "beta"])
      runtime = ::Sebas::Context::CompactionRuntime.resolve(builtin_config, "main", legacy, store: store)
      outcome = runtime.run(input, ccr_task(key))
      outcome.ok?.should be_true
      outcome.summary.should eq("configured builtin")
      legacy.calls.should eq(1)
      builtin_audit = outcome.audit_record || raise "builtin audit missing"
      builtin_audit.compactor_id.should eq("builtin")

      plugin_yaml = "plugins:\n  dir: #{plugin_root.to_s.to_json}\n" \
                    "context:\n  compactor: plugin:plug-compactor\n  on_error: fail_closed\n" \
                    "agents:\n  main:\n    model: fake/chat\n"
      plugin_config = ::Sebas::Platform::Config::Loader.from_content(plugin_yaml, config_dir: dir)
      plugin = CcrPluginCompactor.new
      plugin.plugin_id = "plug-compactor"
      plugin.plugin_version = "1.2.3"
      plugin_runtime = ::Sebas::Context::CompactionRuntime.resolve(plugin_config, "main", legacy,
        resolver: ->(plugin_id : String) {
          ::Sebas::Context::CompactorSnapshot.plugin(plugin_id, plugin, "1.2.3")
        }, store: store)
      plugin_outcome = plugin_runtime.run(input, ccr_task(key, "seg-plugin", 2_i64))
      plugin_outcome.ok?.should be_true
      plugin_outcome.compactor_id.should eq("plugin:plug-compactor")
      plugin_outcome.plugin_version.should eq("1.2.3")
      plugin.calls.should eq(1)
      plugin_audit = plugin_outcome.audit_record || raise "plugin audit missing"
      plugin_audit.plugin_version.should eq("1.2.3")

      legacy_before = legacy.calls
      fail_runtime = ::Sebas::Context::CompactionRuntime.resolve(plugin_config, "main", legacy, store: store)
      failed = fail_runtime.run(input, ccr_task(key, "seg-unavail", 2_i64))
      failed.ok?.should be_false
      failed.error_code.should eq(::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE)
      legacy.calls.should eq(legacy_before)

      fallback_yaml = plugin_yaml.gsub("on_error: fail_closed", "on_error: builtin")
      fallback_config = ::Sebas::Platform::Config::Loader.from_content(fallback_yaml, config_dir: dir)
      fallback_runtime = ::Sebas::Context::CompactionRuntime.resolve(fallback_config, "main", legacy, store: store)
      fallback = fallback_runtime.run(input, ccr_task(key, "seg-fallback", 2_i64))
      fallback.ok?.should be_true
      fallback.fallback_used?.should be_true
      fallback.primary_error_code.should eq(::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE)
      fallback.summary.should eq("configured builtin")
      legacy.calls.should eq(legacy_before + 1)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "archive 压缩走同一运行时：摘要行与成功审计同事务、审计不含正文" do
    ccr_env do |store, lifecycle, key|
      body_marker = "ARCHIVE_BODY_MARKER_1"
      lifecycle.touch(key, "main")
      store.append_transcript(key, "user", body_marker)
      store.append_transcript(key, "agent", "reply body")
      legacy = CcrLegacyCompactor.new("archive summary", 8, 0)
      lifecycle.session_compactor = legacy
      lifecycle.compaction_runner = ::Sebas::Sessions::Compaction::CompactionRunner.new
      lifecycle.archive(key).should be_true
      row = store.transcripts(key).find! { |transcript| transcript.role == "compaction" }
      row.content.should eq("archive summary")
      audits = store.compaction_audits(key)
      audits.size.should eq(1)
      audits.first.source.should eq("archive")
      audits.first.status.should eq("success")
      audits.first.summary_version.should eq("builtin.v1")
      audits.first.source_message_ids.to_s.should contain("1")
      audits.first.audit_json.should_not contain(body_marker)
      audits.first.audit_json.should_not contain("archive summary")
    end
  end
end
