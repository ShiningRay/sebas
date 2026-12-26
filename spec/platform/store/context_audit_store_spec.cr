require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/platform/store/schema_migrations"
require "../../../src/sessions/lifecycle/lifecycle"

private def cas_env(& : ::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-context-audit-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  begin
    yield store, lifecycle, dir
  ensure
    store.close
    FileUtils.rm_rf(dir)
  end
end

private def cas_context_record(session_key : String, turn_id : String, round : Int32,
                               payload : String, hash : String) : ::Sebas::Platform::Store::ContextTurnAuditRecord
  ::Sebas::Platform::Store::ContextTurnAuditRecord.new(
    session_key: session_key, turn_id: turn_id, round: round, status: "ok",
    builder_id: "plugin:ctx-test", builder_version: "1.0.0",
    used_builder_id: "plugin:ctx-test", used_builder_version: "1.0.0",
    fallback_used: false, model_provider: "fake", model: "chat",
    plugin_snapshot: %({"builder":{"id":"plugin:ctx-test","version":"1.0.0"}}),
    summary_hash: nil, summary_hashes: "[]", message_refs: "[]",
    snapshot_hash: hash, snapshot_json: payload, token_estimate: 12,
    budget_tokens: 0, audit_json: %({"event":"context_turn_audit","snapshot_hash":"#{hash}"}),
    created_at: "")
end

private def cas_compaction_record(session_key : String, segment_id : String,
                                  anchor : Int64, audit_id : String = "audit-1",
                                  summary_hash : String = "sha256:sum",
                                  source_hash : String = "sha256:src",
                                  audit_json : String = %({"event":"compaction","status":"success","fallback_used":false})) \
   : ::Sebas::Platform::Store::CompactionAuditRecord
    ::Sebas::Platform::Store::CompactionAuditRecord.new(
      audit_id: audit_id, session_key: session_key, agent_id: "main",
      segment_id: segment_id, anchor: anchor, source: "idle",
      status: "success", compactor_id: "builtin", compactor_version: "builtin.v1",
      summary_version: "builtin.v1", summary_hash: summary_hash,
      source_hash: source_hash, previous_summary_hash: nil,
      source_first_message_id: "1", source_last_message_id: "2",
      source_message_ids: %(["1","2"]), retention_boundary: %({"retained_messages":0,"dropped_messages":2}),
      estimated_tokens: 10, budget_tokens: 0,
      audit_json: audit_json)
  end

describe "context audit / compaction audit store（M12.7-WP4 #1157 E11–E12）" do
  it "v26 新库：只向前迁移、上下文审计幂等与 hash 冲突 fail-closed、压缩审计读写" do
    cas_env do |store, _lifecycle, _dir|
      ::Sebas::Platform::Store::SchemaMigrator.current_version(store.db).should eq(26)
      columns = [] of String
      store.db.query("PRAGMA table_info(session_topic_segments)") do |result_set|
        result_set.each do
          result_set.read(Int64)
          columns << result_set.read(String)
          result_set.read(String)
          result_set.read(Int64)
          result_set.read(String?)
          result_set.read(Int64)
        end
      end
      %w[summary_version summary_hash source_hash source_message_ids previous_summary_hash
        first_retained_message_id retained_messages dropped_messages compaction_audit].each do |col|
        columns.should contain(col)
      end
      table = store.db.query_one?(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='context_turn_audits'", as: String?)
      table.should eq("context_turn_audits")
      audit_table = store.db.query_one?(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='session_compaction_audits'", as: String?)
      audit_table.should eq("session_compaction_audits")

      payload = %({"messages":[{"role":"user","content":"hello"}]})
      hash = Digest::SHA256.hexdigest(payload)
      record = cas_context_record("s1", "turn:1", 1, payload, hash)
      stored = store.record_context_turn_audit(record)
      stored.created_at.should_not be_empty
      stored.snapshot_hash.should eq(hash)
      replayed = store.record_context_turn_audit(record)
      replayed.created_at.should eq(stored.created_at)
      store.context_turn_audits("s1", "turn:1").size.should eq(1)
      loaded = store.context_turn_audit("s1", "turn:1", 1) || raise "context audit missing"
      loaded.snapshot_hash.should eq(hash)
      latest = store.latest_context_turn_audit("s1") || raise "latest context audit missing"
      latest.turn_id.should eq("turn:1")
      store.memo_get("context_audit:s1:turn:1:1").should eq(hash)

      conflict = record_with_json(record, %({"messages":[{"role":"user","content":"changed"}]}),
        Digest::SHA256.hexdigest(%({"messages":[{"role":"user","content":"changed"}]})))
      expect_raises(::Sebas::Platform::Store::ContextAuditConflictError, /snapshot hash conflict/) do
        store.record_context_turn_audit(conflict)
      end
      store.context_turn_audits("s1", "turn:1").size.should eq(1)

      compaction = cas_compaction_record("s1", "seg-1", 2_i64)
      store.record_compaction_audit(compaction).should be_true
      store.record_compaction_audit(compaction).should be_false
      store.compaction_audits("s1").size.should eq(1)
      loaded_compaction = store.compaction_audit("audit-1") || raise "compaction audit missing"
      loaded_compaction.summary_hash.should eq("sha256:sum")
      other = cas_compaction_record("s1", "seg-1", 2_i64,
        audit_json: %({"event":"compaction","status":"success","fallback_used":true}))
      expect_raises(::Sebas::Platform::Store::ContextAuditConflictError, /audit id conflict/) do
        store.record_compaction_audit(other)
      end
    end
  end

  it "话题段封口原子写摘要元数据与压缩审计：无来源摘要拒绝、前序 hash 链、memo 幂等" do
    cas_env do |store, lifecycle, _dir|
      key = "agent:main:acc:email:seg@example.com"
      lifecycle.touch(key, "main")
      store.append_transcript(key, "user", "row1")
      store.append_transcript(key, "agent", "row2")
      open = store.open_topic_segment(key) || raise "open topic segment missing"
      summary = ::Sebas::Platform::Store::TopicSegmentSummary.new(
        "摘要一", 10, "主题", false, nil, "builtin.v1", "sha256:sum1",
        "sha256:src1", "1", "2", ["1", "2"], nil, 0, 2, nil,
        %({"event":"compaction","summary_version":"builtin.v1"}))
      audit = cas_compaction_record(key, open.segment_id, 2_i64, "audit-seg-1",
        summary_hash: "sha256:sum1", source_hash: "sha256:src1",
        audit_json: %({"event":"compaction","summary_version":"builtin.v1"}))
      sealed = store.seal_topic_segment(key, 2_i64, summary, source: "idle", compaction_audit: audit)
      sealed.should_not be_nil
      row = store.sealed_topic_segments(key, 5).first
      row.summary_text.should eq("摘要一")
      row.summary_version.should eq("builtin.v1")
      row.summary_hash.should eq("sha256:sum1")
      row.source_hash.should eq("sha256:src1")
      row.source_message_ids.should eq(["1", "2"])
      row.source_first_message_id.should eq("1")
      row.source_last_message_id.should eq("2")
      row.dropped_messages.should eq(2)
      row.compaction_audit_json.to_s.should contain("builtin.v1")
      store.compaction_audit("audit-seg-1").should_not be_nil
      memo = store.memo_get("compaction:#{open.segment_id}:2")
      memo.should_not be_nil
      memo.to_s.should contain("sha256:sum1")

      # 再次以同段/同摘要调用：open 段已封口，不覆盖既有摘要
      second = store.seal_topic_segment(key, 2_i64, summary, source: "idle", compaction_audit: audit)
      second.should be_nil
      store.sealed_topic_segments(key, 5).first.summary_text.should eq("摘要一")

      # 新 open 段封口携带前序 hash 链；错链拒绝
      store.append_transcript(key, "user", "row3")
      store.append_transcript(key, "agent", "row4")
      open2 = store.ensure_open_topic_segment(key) || raise "second topic segment missing"
      chain_bad = ::Sebas::Platform::Store::TopicSegmentSummary.new(
        "摘要二", 8, nil, false, nil, "builtin.v1", "sha256:sum2",
        "sha256:src2", "3", "4", ["3", "4"], nil, 0, 2, "wrong-previous", nil)
      expect_raises(::Sebas::Platform::Store::StoreError, /previous hash mismatch/) do
        store.seal_topic_segment(key, 4_i64, chain_bad)
      end
      chain_ok = ::Sebas::Platform::Store::TopicSegmentSummary.new(
        "摘要二", 8, nil, false, nil, "builtin.v1", "sha256:sum2",
        "sha256:src2", "3", "4", ["3", "4"], nil, 0, 2, "sha256:sum1", nil)
      store.seal_topic_segment(key, 4_i64, chain_ok).should_not be_nil
      rows = store.sealed_topic_segments(key, 5)
      rows.size.should eq(2)
      rows.find! { |segment| segment.segment_id == open2.segment_id }.previous_summary_hash.should eq("sha256:sum1")

      # 无来源摘要覆盖（有 summary_version 但无 source_hash/source_message_ids）拒绝
      store.append_transcript(key, "user", "row5")
      store.append_transcript(key, "agent", "row6")
      store.ensure_open_topic_segment(key).should_not be_nil
      sourceless = ::Sebas::Platform::Store::TopicSegmentSummary.new(
        "无来源覆盖", 4, nil, false, nil, "builtin.v1")
      expect_raises(::Sebas::Platform::Store::StoreError, /sourceless overwrite/) do
        store.seal_topic_segment(key, 6_i64, sourceless)
      end
      store.open_topic_segment(key).should_not be_nil
    end
  end

  it "v25 存量库升级到 v26：旧话题段保留、新列/新表可用、再次打开不重跑" do
    dir = Path[Dir.tempdir, "sebas-context-audit-legacy-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    path = dir / "legacy.db"
    begin
      db = DB.open("sqlite3:#{path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
      ::Sebas::Platform::Store::SchemaMigrator.migrate(
        db, ::Sebas::Platform::Store::MIGRATIONS.select { |migration| migration.version <= 25 }).size.should eq(25)
      db.exec("INSERT INTO session_topic_segments " \
              "(segment_id, session_key, seq, status, first_transcript_id, last_transcript_id, " \
              "summary_text, summary_tokens, topic_title, has_open_items, model, created_at, sealed_at) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        "seg-old", "legacy-session", 1, "sealed", 1, 1, "旧摘要", 5, "旧主题", 0, nil,
        "2026-01-01T00:00:00Z", "2026-01-01T00:00:01Z")
      db.close

      store = ::Sebas::Platform::Store::Store.new(path)
      begin
        ::Sebas::Platform::Store::SchemaMigrator.current_version(store.db).should eq(26)
        rows = store.sealed_topic_segments("legacy-session", 5)
        rows.size.should eq(1)
        rows.first.summary_text.should eq("旧摘要")
        rows.first.summary_version.should be_nil
        rows.first.source_message_ids.should be_empty
        # 新表在存量库升级后可直接读写
        payload = %({"messages":[{"role":"user","content":"legacy"}]})
        hash = Digest::SHA256.hexdigest(payload)
        record = cas_context_record("legacy-session", "turn:legacy", 1, payload, hash)
        store.record_context_turn_audit(record).snapshot_hash.should eq(hash)
        store.record_compaction_audit(cas_compaction_record("legacy-session", "seg-old", 1_i64, "legacy-audit")).should be_true
      ensure
        store.close
      end
      reopened = ::Sebas::Platform::Store::Store.new(path)
      begin
        ::Sebas::Platform::Store::SchemaMigrator.current_version(reopened.db).should eq(26)
        reopened.context_turn_audit("legacy-session", "turn:legacy", 1).should_not be_nil
        reopened.compaction_audit("legacy-audit").should_not be_nil
      ensure
        reopened.close
      end
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end

private def record_with_json(record : ::Sebas::Platform::Store::ContextTurnAuditRecord,
                             payload : String, hash : String) \
   : ::Sebas::Platform::Store::ContextTurnAuditRecord
    ::Sebas::Platform::Store::ContextTurnAuditRecord.new(
      record.session_key, record.turn_id, record.round, record.status, record.builder_id,
      record.builder_version, record.used_builder_id, record.used_builder_version,
      record.fallback_used, record.model_provider, record.model, record.plugin_snapshot,
      record.summary_hash, record.summary_hashes, record.message_refs, hash, payload,
      record.token_estimate, record.budget_tokens, record.audit_json, record.created_at)
  end
