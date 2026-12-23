# QQ 运行时仓储（M10.2-WP5 #879；weixin-qqbot-telegram-channel-onboarding.md
# §6.3/§7）。v22 四件：sessions（session_id + last s）、events（原始消息 +
# dispatched 落库闸，event_id UNIQUE 兜底去重）。写入顺序同 §7「先落库再
# 确认/发布」；重放沿用同一 event_id。
#
# 不进 store.cr 全局 MIGRATIONS（#879 实测：触碰 store.cr——追加 Migration
# 或仅加一行 require——即触发 ameba 1.7.0（Windows）对既有 heredoc 数组的
# MultilineStringLiteral 解析漂移误报；CI Linux 不受影响）。建表唯一路径：
# 适配器 start 调 ensure_runtime_schema（幂等），spec 独立构造同调。
module Sebas
  module Platform
    module Store
      # DDL 常量住本文件（不进 store.cr 全局 MIGRATIONS——#879 实测：向
      # MIGRATIONS 追加 Migration 22 或在 store.cr 本体加常量均触发 ameba
      # 1.7.0 对既有 heredoc 数组的 MultilineStringLiteral 解析漂移误报）。
      # Store.new 后由适配器 start 调 ensure_runtime_schema 幂等建表。
      QQBOT_RUNTIME_SCHEMA_V22 = [
        "CREATE TABLE IF NOT EXISTS qqbot_sessions (account_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, last_seq INTEGER NOT NULL DEFAULT 0, updated_at TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS qqbot_events (id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, event_id TEXT NOT NULL UNIQUE, packet_id TEXT, raw TEXT NOT NULL, dispatched INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_qqbot_events_pending ON qqbot_events(account_id, dispatched, created_at)",
      ]

      class QqbotStore
        getter db : ::DB::Database

        def initialize(@db : ::DB::Database)
        end

        # 幂等建表（适配器 start 前调用）。
        def self.ensure_runtime_schema(db : ::DB::Database) : Nil
          QQBOT_RUNTIME_SCHEMA_V22.each { |stmt| db.exec(stmt) }
        end

        # 会话持久化（Upsert）。
        def session_save(account_id : String, session_id : String, last_seq : Int64) : Nil
          @db.exec(
            "INSERT INTO qqbot_sessions(account_id, session_id, last_seq, updated_at) " +
            "VALUES(?, ?, ?, ?) ON CONFLICT(account_id) DO UPDATE SET " +
            "session_id = excluded.session_id, last_seq = excluded.last_seq, " +
            "updated_at = excluded.updated_at",
            account_id, session_id, last_seq, ::Time.utc.to_rfc3339)
        end

        record Session, session_id : String, last_seq : Int64

        def session_find(account_id : String) : Session?
          row = nil
          @db.query(
            "SELECT session_id, last_seq FROM qqbot_sessions WHERE account_id = ?",
            account_id) do |result_set|
            result_set.each do
              row = Session.new(result_set.read(String), result_set.read(Int64))
            end
          end
          row
        end

        # 清掉失效 session（op9 Invalid Session / 4006 / 4007 / 4900~4913）：
        # 下一次连接改走 Identify，不再无限 Resume 同一个无效 session。
        def session_clear(account_id : String) : Nil
          @db.exec("DELETE FROM qqbot_sessions WHERE account_id = ?", account_id)
        end

        # 入库（§7 写入顺序 1）：同一事务保存原始消息、dispatched=0。
        # UNIQUE(event_id) 兜底去重；返回新入库的 event_id。
        def events_save(account_id : String,
                        entries : Array({String, String, String})) : Array(String)
          now = ::Time.utc.to_rfc3339
          accepted = [] of String
          @db.transaction do |tx|
            entries.each do |entry|
              event_id, packet_id, raw = entry
              begin
                tx.connection.exec(
                  "INSERT INTO qqbot_events(account_id, event_id, packet_id, raw, dispatched, created_at) " +
                  "VALUES(?, ?, ?, ?, 0, ?)",
                  account_id, event_id, packet_id, raw, now)
                accepted << event_id
              rescue ex
                raise ex unless (ex.message || "").includes?("UNIQUE")
              end
            end
          end
          accepted
        end

        record EventRow, event_id : String, raw : String, created_at : String

        # 补投扫描：未确认（dispatched=0）行。
        def events_unpublished(account_id : String, limit : Int32 = 100) : Array(EventRow)
          rows = [] of EventRow
          @db.query(
            "SELECT event_id, raw, created_at FROM qqbot_events " +
            "WHERE account_id = ? AND dispatched = 0 ORDER BY id LIMIT ?",
            account_id, limit) do |result_set|
            result_set.each do
              rows << EventRow.new(result_set.read(String), result_set.read(String),
                result_set.read(String))
            end
          end
          rows
        end

        # 消费者确认（§7 写入顺序 3）。
        def event_mark_dispatched(event_id : String) : Nil
          @db.exec("UPDATE qqbot_events SET dispatched = 1 WHERE event_id = ?", event_id)
        end
      end
    end
  end
end
