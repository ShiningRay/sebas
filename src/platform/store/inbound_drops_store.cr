require "../../log"

# email 丢弃可观测表（M12.3-WP3 #1040；契约 email-inbound-normalization.md §5.5）。
# 只记录元数据（event/session/channel/account/peer/reason/bytes/created_at/
# notified_at），绝不记录正文或原邮件内容；仅 email 的 no_binding 与
# admission_rejected 写入。
module Sebas
  module Platform
    module Store
      INBOUND_DROPS_SCHEMA_V25 = [
        <<-SQL,
          CREATE TABLE IF NOT EXISTS inbound_drops (
            id           INTEGER PRIMARY KEY AUTOINCREMENT,
            event_id     TEXT NOT NULL,
            session_key  TEXT,
            channel_type TEXT NOT NULL,
            account_id   TEXT NOT NULL,
            peer         TEXT NOT NULL,
            reason       TEXT NOT NULL,
            bytes        INTEGER NOT NULL,
            created_at   TEXT NOT NULL,
            notified_at  TEXT
          )
          SQL
        "CREATE INDEX IF NOT EXISTS idx_inbound_drops_session_notified " \
        "ON inbound_drops (session_key, notified_at)",
      ]

      record InboundDropRow,
        id : Int64,
        event_id : String,
        session_key : String?,
        channel_type : String,
        account_id : String,
        peer : String,
        reason : String,
        bytes : Int32,
        created_at : String,
        notified_at : String?

      module InboundDropsStoreMethods
        DROP_COLUMNS =
          "id, event_id, session_key, channel_type, account_id, peer, reason, bytes, created_at, notified_at"

        def record_inbound_drop(event_id : String, session_key : String?, channel_type : String,
                                account_id : String, peer : String, reason : String,
                                bytes : Int32 | Int64 = 0_i64,
                                created_at : String | ::Time = ::Time.utc,
                                notified_at : String | ::Time? = nil) : Int64
          result = @db.exec(
            "INSERT INTO inbound_drops (event_id, session_key, channel_type, account_id, peer, reason, bytes, created_at, notified_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
            event_id, session_key, channel_type, account_id, peer, reason,
            bytes.to_i64, timestamp_text(created_at), notified_at.try { |value| timestamp_text(value) }
          )
          result.last_insert_id
        end

        def insert_inbound_drop(event_id : String, session_key : String?, channel_type : String,
                                account_id : String, peer : String, reason : String,
                                bytes : Int32 | Int64 = 0_i64,
                                created_at : String | ::Time = ::Time.utc,
                                notified_at : String | ::Time? = nil) : Int64
          record_inbound_drop(event_id, session_key, channel_type, account_id, peer, reason,
            bytes, created_at, notified_at)
        end

        def inbound_drop(id : Int64 | Int32 | String) : InboundDropRow?
          @db.query_one?(
            "SELECT #{DROP_COLUMNS} FROM inbound_drops WHERE id = ?",
            id.to_s.to_i64
          ) { |result_set| read_inbound_drop_row(result_set) }
        end

        # created_at 倒序；可选 session_key 过滤；limit 仅用于调用方裁剪。
        def inbound_drops(limit : Int32 = 50, session_key : String? = nil) : Array(InboundDropRow)
          raise StoreError.new("inbound_drops limit must be >= 0") if limit < 0
          rows = [] of InboundDropRow
          sql = "SELECT #{DROP_COLUMNS} FROM inbound_drops"
          args = [] of ::DB::Any
          if key = session_key
            sql += " WHERE session_key = ?"
            args << key
          end
          sql += " ORDER BY created_at DESC, id DESC LIMIT ?"
          args << limit
          @db.query(sql, args: args) do |result_set|
            result_set.each { rows << read_inbound_drop_row(result_set) }
          end
          rows
        end

        def inbound_drops_for_session(session_key : String, limit : Int32 = 50) : Array(InboundDropRow)
          inbound_drops(limit, session_key)
        end

        # 下一轮系统提示用：本会话尚未通知的 drop，按发生顺序返回。
        def unnotified_inbound_drops(session_key : String, limit : Int32 = 100) : Array(InboundDropRow)
          raise StoreError.new("inbound_drops limit must be >= 0") if limit < 0
          rows = [] of InboundDropRow
          @db.query(
            "SELECT #{DROP_COLUMNS} FROM inbound_drops WHERE session_key = ? AND notified_at IS NULL " \
            "ORDER BY created_at ASC, id ASC LIMIT ?",
            session_key, limit
          ) do |result_set|
            result_set.each { rows << read_inbound_drop_row(result_set) }
          end
          rows
        end

        def mark_inbound_drops_notified(ids : Array(Int64), notified_at : String | ::Time = ::Time.utc) : Int32
          return 0 if ids.empty?
          ts = timestamp_text(notified_at)
          changed = 0
          ids.each do |id|
            changed += @db.exec(
              "UPDATE inbound_drops SET notified_at = ? WHERE id = ? AND notified_at IS NULL",
              ts, id
            ).rows_affected.to_i32
          end
          changed
        end

        def mark_inbound_drop_notified(id : Int64 | Int32 | String, notified_at : String | ::Time = ::Time.utc) : Bool
          @db.exec(
            "UPDATE inbound_drops SET notified_at = ? WHERE id = ? AND notified_at IS NULL",
            timestamp_text(notified_at), id.to_s.to_i64
          ).rows_affected > 0
        end

        def inbound_drops_count(session_key : String? = nil) : Int64
          if key = session_key
            @db.scalar("SELECT COUNT(*) FROM inbound_drops WHERE session_key = ?", key).as(Int64)
          else
            @db.scalar("SELECT COUNT(*) FROM inbound_drops").as(Int64)
          end
        end

        def delete_inbound_drops(session_key : String? = nil) : Int32
          if key = session_key
            @db.exec("DELETE FROM inbound_drops WHERE session_key = ?", key).rows_affected.to_i32
          else
            @db.exec("DELETE FROM inbound_drops").rows_affected.to_i32
          end
        end

        private def timestamp_text(value : String | ::Time) : String
          value.is_a?(String) ? value : value.to_rfc3339
        end

        private def read_inbound_drop_row(result_set : ::DB::ResultSet) : InboundDropRow
          InboundDropRow.new(
            result_set.read(Int64),
            result_set.read(String),
            result_set.read(String?),
            result_set.read(String),
            result_set.read(String),
            result_set.read(String),
            result_set.read(String),
            result_set.read(Int64).to_i32,
            result_set.read(String),
            result_set.read(String?),
          )
        end
      end
    end
  end
end
