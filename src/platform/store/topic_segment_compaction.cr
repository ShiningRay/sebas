require "json"
require "digest/sha256"
require "./context_audit_store"

module Sebas
  module Platform
    module Store
      module TopicSegmentCompactionMethods
        # 把 open 段行置 sealed：写入锚点与调用方注入的摘要字段。只落段行，不写转写。
        private def seal_open_row(conn : ::DB::Connection, open : TopicSegment, anchor : Int64,
                                  summary : TopicSegmentSummary, at : String) : Nil
          source_ids = summary.source_message_ids.empty? ? nil : summary.source_message_ids.to_json
          updated = conn.exec(
            "UPDATE session_topic_segments SET status = 'sealed', last_transcript_id = ?, sealed_at = ?, " \
            "summary_text = ?, summary_tokens = ?, topic_title = ?, has_open_items = ?, model = ?, " \
            "summary_version = ?, summary_hash = ?, source_hash = ?, source_first_message_id = ?, " \
            "source_last_message_id = ?, source_message_ids = ?, first_retained_message_id = ?, " \
            "retained_messages = ?, dropped_messages = ?, previous_summary_hash = ?, compaction_audit = ? " \
            "WHERE segment_id = ? AND status = 'open'",
            anchor, at, summary.summary_text, summary.summary_tokens, summary.topic_title,
            summary.has_open_items ? 1 : 0, summary.model, summary.summary_version,
            summary.summary_hash, summary.source_hash, summary.source_first_message_id,
            summary.source_last_message_id, source_ids, summary.first_retained_message_id,
            summary.retained_messages, summary.dropped_messages, summary.previous_summary_hash,
            summary.compaction_audit, open.segment_id
          )
          if updated.rows_affected != 1
            raise StoreError.new("话题段封口未更新 open 行：#{open.segment_id}")
          end
        end

        private def resolve_compaction_summary!(conn : ::DB::Connection, session_key : String,
                                                summary : TopicSegmentSummary) : TopicSegmentSummary
          return summary unless summary.compaction_metadata?
          version = summary.summary_version.to_s.strip
          raise StoreError.new("compaction summary requires summary_version") if version.empty?
          text = summary.summary_text
          if text.nil? || text.strip.empty?
            raise StoreError.new("compaction summary text must not be empty")
          end
          source_hash = summary.source_hash
          if source_hash.nil? || source_hash.strip.empty?
            raise StoreError.new("compaction summary requires source_hash (sourceless overwrite rejected)")
          end
          if summary.source_message_ids.empty?
            raise StoreError.new("compaction summary requires source_message_ids (sourceless overwrite rejected)")
          end
          actual_previous = previous_sealed_summary_hash(conn, session_key)
          if provided = summary.previous_summary_hash
            if !provided.strip.empty? && provided != actual_previous
              raise StoreError.new("compaction summary previous hash mismatch: #{provided}")
            end
          end
          TopicSegmentSummary.new(
            text, summary.summary_tokens, summary.topic_title, summary.has_open_items,
            summary.model, version, summary.summary_hash || Digest::SHA256.hexdigest(text),
            source_hash, summary.source_first_message_id, summary.source_last_message_id,
            summary.source_message_ids, summary.first_retained_message_id,
            summary.retained_messages, summary.dropped_messages, actual_previous,
            summary.compaction_audit)
        end

        private def previous_sealed_summary_hash(conn : ::DB::Connection,
                                                 session_key : String) : String?
          hash = conn.query_one?(
            "SELECT summary_hash FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'sealed' ORDER BY seq DESC LIMIT 1",
            session_key, as: String?)
          return hash if hash && !hash.empty?
          text = conn.query_one?(
            "SELECT summary_text FROM session_topic_segments " \
            "WHERE session_key = ? AND status = 'sealed' ORDER BY seq DESC LIMIT 1",
            session_key, as: String?)
          text && !text.empty? ? Digest::SHA256.hexdigest(text) : nil
        end

        private def write_compaction_memo!(conn : ::DB::Connection,
                                           open : TopicSegment, anchor : Int64,
                                           summary : TopicSegmentSummary, at : String) : Nil
          key = "compaction:#{open.segment_id}:#{anchor}"
          value = {
            summary_version:        summary.summary_version,
            summary_hash:           summary.summary_hash,
            source_hash:            summary.source_hash,
            source_message_ids:     summary.source_message_ids,
            previous_summary_hash:  summary.previous_summary_hash,
            first_retained_message: summary.first_retained_message_id,
            retained_messages:      summary.retained_messages,
            dropped_messages:       summary.dropped_messages,
          }.to_json
          inserted = conn.exec(
            "INSERT OR IGNORE INTO memos (key, value, created_at) VALUES (?, ?, ?)",
            key, value, at).rows_affected > 0
          return if inserted
          existing = conn.query_one?("SELECT value FROM memos WHERE key = ?", key, as: String)
          if existing && existing != value
            raise StoreError.new("compaction idempotency conflict: #{key}")
          end
        end

        # 开下一段（TOPIC_SEGMENT_OPEN_SQL 自带守卫：无 open 段才插入）

        private def parse_source_message_ids(raw : String?) : Array(String)
          return [] of String if raw.nil? || raw.strip.empty?
          parsed = JSON.parse(raw)
          return [] of String unless parsed.as_a?
          parsed.as_a.map(&.as_s)
        rescue ::JSON::ParseException
          [] of String
        end
      end
    end
  end
end
