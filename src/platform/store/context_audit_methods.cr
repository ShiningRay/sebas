require "./context_audit_store"

module Sebas
  module Platform
    module Store
      module ContextAuditStoreMethods
        CONTEXT_TURN_AUDIT_COLUMNS = "session_key, turn_id, round, status, builder_id, builder_version, " \
                                     "used_builder_id, used_builder_version, fallback_used, model_provider, " \
                                     "model, plugin_snapshot, summary_hash, summary_hashes, message_refs, " \
                                     "snapshot_hash, snapshot_json, token_estimate, budget_tokens, audit_json, created_at"

        COMPACTION_AUDIT_COLUMNS = "audit_id, session_key, agent_id, segment_id, anchor, source, event_id, " \
                                   "status, compactor_id, compactor_version, plugin_id, plugin_version, " \
                                   "fallback_used, primary_error_code, error_code, summary_version, summary_hash, " \
                                   "source_hash, previous_summary_hash, source_first_message_id, " \
                                   "source_last_message_id, source_message_ids, retention_boundary, " \
                                   "estimated_tokens, budget_tokens, audit_json, created_at"

        # 规范化上下文审计写入（幂等：同键同快照 hash 返回既有行；hash 冲突 fail-closed）。
        def record_context_turn_audit(record : ContextTurnAuditRecord) : ContextTurnAuditRecord
          validate_context_turn_audit!(record)
          stored = record
          conflict = false
          @db.transaction do |tx|
            conn = tx.connection
            if existing = query_context_turn_audit(conn, record.session_key, record.turn_id, record.round)
              unless existing.snapshot_hash == record.snapshot_hash &&
                     existing.snapshot_json == record.snapshot_json
                conflict = true
                next
              end
              stored = existing
              next
            end
            created = record.created_at.strip.empty? ? now : record.created_at
            conn.exec(
              "INSERT INTO context_turn_audits (#{CONTEXT_TURN_AUDIT_COLUMNS}) " \
              "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
              record.session_key, record.turn_id, record.round.to_i64, record.status,
              record.builder_id, record.builder_version, record.used_builder_id,
              record.used_builder_version, record.fallback_used ? 1 : 0, record.model_provider,
              record.model, record.plugin_snapshot, record.summary_hash, record.summary_hashes,
              record.message_refs, record.snapshot_hash, record.snapshot_json,
              record.token_estimate.to_i64, record.budget_tokens.to_i64, record.audit_json, created)
            conn.exec(
              "INSERT OR IGNORE INTO memos (key, value, created_at) VALUES (?, ?, ?)",
              context_audit_memo_key(record.session_key, record.turn_id, record.round),
              record.snapshot_hash, created)
            stored = with_created_at(record, created)
          end
          if conflict
            raise ContextAuditConflictError.new(
              "context audit snapshot hash conflict (session=#{record.session_key} " \
              "turn=#{record.turn_id} round=#{record.round})")
          end
          stored
        end

        def context_turn_audit(session_key : String, turn_id : String, round : Int32) : ContextTurnAuditRecord?
          @db.query_one?(
            "SELECT #{CONTEXT_TURN_AUDIT_COLUMNS} FROM context_turn_audits " \
            "WHERE session_key = ? AND turn_id = ? AND round = ?",
            session_key, turn_id, round.to_i64,
          ) do |result_set|
            context_turn_audit_from(result_set)
          end
        end

        def context_turn_audits(session_key : String, turn_id : String) : Array(ContextTurnAuditRecord)
          rows = [] of ContextTurnAuditRecord
          @db.query(
            "SELECT #{CONTEXT_TURN_AUDIT_COLUMNS} FROM context_turn_audits " \
            "WHERE session_key = ? AND turn_id = ? ORDER BY round ASC",
            session_key, turn_id,
          ) do |result_set|
            result_set.each { rows << context_turn_audit_from(result_set) }
          end
          rows
        end

        def latest_context_turn_audit(session_key : String) : ContextTurnAuditRecord?
          @db.query_one?(
            "SELECT #{CONTEXT_TURN_AUDIT_COLUMNS} FROM context_turn_audits " \
            "WHERE session_key = ? ORDER BY created_at DESC, turn_id DESC, round DESC LIMIT 1",
            session_key,
          ) do |result_set|
            context_turn_audit_from(result_set)
          end
        end

        def context_turn_audit_memo_key(session_key : String, turn_id : String, round : Int32) : String
          "context_audit:#{session_key}:#{turn_id}:#{round}"
        end

        # 压缩审计记录（按 audit_id 幂等；同 id 不同内容视为冲突 fail-closed）。
        def record_compaction_audit(record : CompactionAuditRecord) : Bool
          validate_compaction_audit!(record)
          inserted = false
          @db.transaction do |tx|
            inserted = insert_compaction_audit_row(tx.connection, record)
          end
          inserted
        end

        # 归档压缩的宿主持久化：摘要转写行与成功审计同事务提交（失败不半写）。
        def append_compaction_transcript(session_key : String, content : String,
                                         audit : CompactionAuditRecord) : TranscriptRow
          safe_content = ::Sebas::Platform::Bus::InboundSanitize.text(content)
          created = now
          rows = [] of TranscriptRow
          @db.transaction do |tx|
            conn = tx.connection
            result = conn.exec(
              "INSERT INTO transcripts (session_key, role, content, created_at, source) " \
              "VALUES (?, ?, ?, ?, ?)",
              session_key, "compaction", safe_content, created, nil)
            created_row = TranscriptRow.new(result.last_insert_id, session_key, "compaction",
              safe_content, created, nil)
            insert_compaction_audit_row(conn, audit)
            rows << created_row
          end
          persisted = rows.first
          append_jsonl(session_key, "compaction", safe_content, created, nil)
          emit_transcript_appended(persisted)
          persisted
        end

        def compaction_audits(session_key : String) : Array(CompactionAuditRecord)
          rows = [] of CompactionAuditRecord
          @db.query(
            "SELECT #{COMPACTION_AUDIT_COLUMNS} FROM session_compaction_audits " \
            "WHERE session_key = ? ORDER BY id ASC", session_key,
          ) do |result_set|
            result_set.each { rows << compaction_audit_from(result_set) }
          end
          rows
        end

        def compaction_audit(audit_id : String) : CompactionAuditRecord?
          @db.query_one?(
            "SELECT #{COMPACTION_AUDIT_COLUMNS} FROM session_compaction_audits WHERE audit_id = ?",
            audit_id,
          ) do |result_set|
            compaction_audit_from(result_set)
          end
        end

        # 最新 sealed 段的摘要 hash（旧行无 hash 时按 summary_text 现算），供摘要版本链。
        def latest_sealed_summary_hash(session_key : String) : String?
          hash = @db.query_one?(
            "SELECT summary_hash FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'sealed' ORDER BY seq DESC LIMIT 1",
            session_key, as: String?)
          return hash if hash && !hash.empty?
          text = @db.query_one?(
            "SELECT summary_text FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'sealed' ORDER BY seq DESC LIMIT 1",
            session_key, as: String?)
          text && !text.empty? ? Digest::SHA256.hexdigest(text) : nil
        end

        # 在调用方事务内写压缩审计（话题段封口原子提交用）。
        def insert_compaction_audit_row(conn : ::DB::Connection, record : CompactionAuditRecord) : Bool
          created = record.created_at.strip.empty? ? now : record.created_at
          inserted = conn.exec(
            "INSERT OR IGNORE INTO session_compaction_audits (#{COMPACTION_AUDIT_COLUMNS}) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            record.audit_id, record.session_key, record.agent_id, record.segment_id,
            record.anchor, record.source, record.event_id, record.status, record.compactor_id,
            record.compactor_version, record.plugin_id, record.plugin_version,
            record.fallback_used ? 1 : 0, record.primary_error_code, record.error_code,
            record.summary_version, record.summary_hash, record.source_hash,
            record.previous_summary_hash, record.source_first_message_id,
            record.source_last_message_id, record.source_message_ids, record.retention_boundary,
            record.estimated_tokens, record.budget_tokens, record.audit_json, created
          ).rows_affected > 0
          unless inserted
            existing = conn.query_one?(
              "SELECT audit_json FROM session_compaction_audits WHERE audit_id = ?",
              record.audit_id, as: String)
            if existing && existing != record.audit_json
              raise ContextAuditConflictError.new(
                "compaction audit id conflict: #{record.audit_id}")
            end
          end
          inserted
        end

        private def validate_context_turn_audit!(record : ContextTurnAuditRecord) : Nil
          if record.session_key.strip.empty? || record.turn_id.strip.empty?
            raise StoreError.new("context audit requires session_key and turn_id")
          end
          if record.round < 1
            raise StoreError.new("context audit round must be positive")
          end
          unless %w[ok failed].includes?(record.status)
            raise StoreError.new("context audit status must be ok or failed")
          end
          if record.snapshot_hash.strip.empty? || record.snapshot_json.strip.empty?
            raise StoreError.new("context audit requires snapshot hash and payload")
          end
          if record.token_estimate < 0 || record.budget_tokens < 0
            raise StoreError.new("context audit token counts must not be negative")
          end
        end

        private def validate_compaction_audit!(record : CompactionAuditRecord) : Nil
          if record.audit_id.strip.empty? || record.session_key.strip.empty?
            raise StoreError.new("compaction audit requires audit_id and session_key")
          end
          unless %w[success fallback failed].includes?(record.status)
            raise StoreError.new("compaction audit status must be success, fallback or failed")
          end
          if record.compactor_id.strip.empty?
            raise StoreError.new("compaction audit requires compactor_id")
          end
          if tokens = record.estimated_tokens
            raise StoreError.new("compaction audit estimated_tokens must not be negative") if tokens < 0
          end
        end

        private def context_audit_memo_key(session_key : String, turn_id : String, round : Int32) : String
          context_turn_audit_memo_key(session_key, turn_id, round)
        end

        private def with_created_at(record : ContextTurnAuditRecord, created : String) : ContextTurnAuditRecord
          ContextTurnAuditRecord.new(
            record.session_key, record.turn_id, record.round, record.status, record.builder_id,
            record.builder_version, record.used_builder_id, record.used_builder_version,
            record.fallback_used, record.model_provider, record.model, record.plugin_snapshot,
            record.summary_hash, record.summary_hashes, record.message_refs, record.snapshot_hash,
            record.snapshot_json, record.token_estimate, record.budget_tokens, record.audit_json,
            created)
        end

        private def query_context_turn_audit(conn : ::DB::Connection, session_key : String,
                                             turn_id : String, round : Int32) : ContextTurnAuditRecord?
          conn.query_one?(
            "SELECT #{CONTEXT_TURN_AUDIT_COLUMNS} FROM context_turn_audits " \
            "WHERE session_key = ? AND turn_id = ? AND round = ?",
            session_key, turn_id, round.to_i64,
          ) do |result_set|
            context_turn_audit_from(result_set)
          end
        end

        private def context_turn_audit_from(result_set : ::DB::ResultSet) : ContextTurnAuditRecord
          ContextTurnAuditRecord.new(
            result_set.read(String),       # session_key
            result_set.read(String),       # turn_id
            result_set.read(Int64).to_i32, # round
            result_set.read(String),       # status
            result_set.read(String),       # builder_id
            result_set.read(String?),      # builder_version
            result_set.read(String),       # used_builder_id
            result_set.read(String?),      # used_builder_version
            result_set.read(Int64) != 0,   # fallback_used
            result_set.read(String?),      # model_provider
            result_set.read(String?),      # model
            result_set.read(String),       # plugin_snapshot
            result_set.read(String?),      # summary_hash
            result_set.read(String),       # summary_hashes
            result_set.read(String),       # message_refs
            result_set.read(String),       # snapshot_hash
            result_set.read(String),       # snapshot_json
            result_set.read(Int64).to_i32, # token_estimate
            result_set.read(Int64).to_i32, # budget_tokens
            result_set.read(String),       # audit_json
            result_set.read(String),       # created_at
          )
        end

        private def compaction_audit_from(result_set : ::DB::ResultSet) : CompactionAuditRecord
          CompactionAuditRecord.new(
            audit_id: result_set.read(String),
            session_key: result_set.read(String),
            agent_id: result_set.read(String?),
            segment_id: result_set.read(String?),
            anchor: result_set.read(Int64?),
            source: result_set.read(String),
            event_id: result_set.read(String?),
            status: result_set.read(String),
            compactor_id: result_set.read(String),
            compactor_version: result_set.read(String?),
            plugin_id: result_set.read(String?),
            plugin_version: result_set.read(String?),
            fallback_used: result_set.read(Int64) != 0,
            primary_error_code: result_set.read(String?),
            error_code: result_set.read(String?),
            summary_version: result_set.read(String?),
            summary_hash: result_set.read(String?),
            source_hash: result_set.read(String?),
            previous_summary_hash: result_set.read(String?),
            source_first_message_id: result_set.read(String?),
            source_last_message_id: result_set.read(String?),
            source_message_ids: result_set.read(String?),
            retention_boundary: result_set.read(String?),
            estimated_tokens: result_set.read(Int64?).try(&.to_i32),
            budget_tokens: result_set.read(Int64?).try(&.to_i32),
            audit_json: result_set.read(String),
            created_at: result_set.read(String),
          )
        end
      end
    end
  end
end
