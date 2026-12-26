# frozen_string_literal: true

require "json"
require "digest/sha256"

# 规范化上下文审计与压缩审计存储（M12.7-WP4 #1157，契约 §8 / §11 E10–E12）：
# - 只向前 schema 迁移 v26：追加 context_turn_audits / session_compaction_audits 表与
#   session_topic_segments 摘要元数据列；不改已发布迁移语句；
# - 上下文审计按 (session_key, turn_id, round) 唯一，重复写入同 hash 幂等，hash
#   冲突 fail-closed（ContextAuditConflictError）；快照正文供重放，审计元数据不含
#   正文/凭据；
# - 压缩审计记录每次成功/回退/失败尝试（audit_id 确定性幂等），与 memo 对齐；
# - 话题段封口写入摘要版本/来源范围/来源 ids/source_hash/summary_hash/保留边界/
#   前序摘要 hash/审计元数据，事务原子提交且禁止无来源摘要覆盖。
module Sebas
  module Platform
    module Store
      class ContextAuditConflictError < ::Exception; end

      CONTEXT_AUDIT_SCHEMA_V26 = [
        <<-SQL, # ameba:disable Style/MultilineStringLiteral
          CREATE TABLE IF NOT EXISTS context_turn_audits (
            session_key           TEXT NOT NULL,
            turn_id               TEXT NOT NULL,
            round                 INTEGER NOT NULL,
            status                TEXT NOT NULL CHECK (status IN ('ok', 'failed')),
            builder_id            TEXT NOT NULL,
            builder_version       TEXT,
            used_builder_id       TEXT NOT NULL,
            used_builder_version  TEXT,
            fallback_used         INTEGER NOT NULL DEFAULT 0,
            model_provider        TEXT,
            model                 TEXT,
            plugin_snapshot       TEXT NOT NULL,
            summary_hash          TEXT,
            summary_hashes        TEXT NOT NULL,
            message_refs          TEXT NOT NULL,
            snapshot_hash         TEXT NOT NULL,
            snapshot_json         TEXT NOT NULL,
            token_estimate        INTEGER NOT NULL,
            budget_tokens         INTEGER NOT NULL DEFAULT 0,
            audit_json            TEXT NOT NULL,
            created_at            TEXT NOT NULL,
            PRIMARY KEY (session_key, turn_id, round)
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_context_turn_audits_session " \
        "ON context_turn_audits (session_key, turn_id, round)",
        <<-SQL, # ameba:disable Style/MultilineStringLiteral
          CREATE TABLE IF NOT EXISTS session_compaction_audits (
            id                      INTEGER PRIMARY KEY AUTOINCREMENT,
            audit_id                TEXT NOT NULL UNIQUE,
            session_key             TEXT NOT NULL,
            agent_id                TEXT,
            segment_id              TEXT,
            anchor                  INTEGER,
            source                  TEXT NOT NULL,
            event_id                TEXT,
            status                  TEXT NOT NULL CHECK (status IN ('success', 'fallback', 'failed')),
            compactor_id            TEXT NOT NULL,
            compactor_version       TEXT,
            plugin_id               TEXT,
            plugin_version          TEXT,
            fallback_used           INTEGER NOT NULL DEFAULT 0,
            primary_error_code      TEXT,
            error_code              TEXT,
            summary_version         TEXT,
            summary_hash            TEXT,
            source_hash             TEXT,
            previous_summary_hash   TEXT,
            source_first_message_id TEXT,
            source_last_message_id  TEXT,
            source_message_ids      TEXT,
            retention_boundary      TEXT,
            estimated_tokens        INTEGER,
            budget_tokens           INTEGER,
            audit_json              TEXT NOT NULL,
            created_at              TEXT NOT NULL
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_session_compaction_audits_session " \
        "ON session_compaction_audits (session_key, id)",
      ]

      TOPIC_SEGMENT_METADATA_MIGRATION_V26 = [
        "ALTER TABLE session_topic_segments ADD COLUMN summary_version TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN summary_hash TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN source_hash TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN source_first_message_id TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN source_last_message_id TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN source_message_ids TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN first_retained_message_id TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN retained_messages INTEGER",
        "ALTER TABLE session_topic_segments ADD COLUMN dropped_messages INTEGER",
        "ALTER TABLE session_topic_segments ADD COLUMN previous_summary_hash TEXT",
        "ALTER TABLE session_topic_segments ADD COLUMN compaction_audit TEXT",
      ]

      record ContextTurnAuditRecord,
        session_key : String,
        turn_id : String,
        round : Int32,
        status : String,
        builder_id : String,
        builder_version : String?,
        used_builder_id : String,
        used_builder_version : String?,
        fallback_used : Bool,
        model_provider : String?,
        model : String?,
        plugin_snapshot : String,
        summary_hash : String?,
        summary_hashes : String,
        message_refs : String,
        snapshot_hash : String,
        snapshot_json : String,
        token_estimate : Int32,
        budget_tokens : Int32,
        audit_json : String,
        created_at : String = "" do
        def plugin_snapshot_parsed : JSON::Any
          JSON.parse(@plugin_snapshot)
        end

        def summary_hashes_parsed : Array(JSON::Any)
          JSON.parse(@summary_hashes).as_a
        end

        def message_refs_parsed : Array(JSON::Any)
          JSON.parse(@message_refs).as_a
        end

        def audit_parsed : JSON::Any
          JSON.parse(@audit_json)
        end
      end

      record CompactionAuditRecord,
        audit_id : String,
        session_key : String,
        agent_id : String? = nil,
        segment_id : String? = nil,
        anchor : Int64? = nil,
        source : String = "unknown",
        event_id : String? = nil,
        status : String = "success",
        compactor_id : String = "builtin",
        compactor_version : String? = nil,
        plugin_id : String? = nil,
        plugin_version : String? = nil,
        fallback_used : Bool = false,
        primary_error_code : String? = nil,
        error_code : String? = nil,
        summary_version : String? = nil,
        summary_hash : String? = nil,
        source_hash : String? = nil,
        previous_summary_hash : String? = nil,
        source_first_message_id : String? = nil,
        source_last_message_id : String? = nil,
        source_message_ids : String? = nil,
        retention_boundary : String? = nil,
        estimated_tokens : Int32? = nil,
        budget_tokens : Int32? = nil,
        audit_json : String = "{}",
        created_at : String = ""
    end
  end
end
