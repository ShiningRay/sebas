# 钉钉 owner 配对记录仓储（M10.3-WP4 #890；dingtalk-channel-onboarding.md §8）。
#
# 独立运行时表（按 QQ/钉钉 inbox 先例不进 store.cr 全局 MIGRATIONS，避开
# ameba 对既有 heredoc 数组的误报）；服务装配时幂等 ensure_runtime_schema。
# 只持久化码哈希与每记录盐：明文码只在生成回执与进程内存出现，绝不落库。
# 每账号同时至多一条 active：部分唯一索引兜底，create_active 同事务把旧
# active 置 superseded 再插入新行。
require "../../log"
require "./store"

module Sebas
  module Platform
    module Store
      DINGTALK_PAIRING_SCHEMA = [
        "CREATE TABLE IF NOT EXISTS dingtalk_pairings (" \
        "id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, " \
        "code_hash TEXT NOT NULL, salt TEXT NOT NULL, agent_id TEXT NOT NULL, " \
        "status TEXT NOT NULL CHECK (status IN ('active','used','superseded','expired','exhausted')), " \
        "failed_attempts INTEGER NOT NULL DEFAULT 0, max_attempts INTEGER NOT NULL, " \
        "rate_window_started_ms INTEGER NOT NULL, rate_window_attempts INTEGER NOT NULL DEFAULT 0, " \
        "expires_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, " \
        "updated_at_ms INTEGER NOT NULL, terminal_at_ms INTEGER)",
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_dingtalk_pairings_active " \
        "ON dingtalk_pairings(account_id) WHERE status = 'active'",
        "CREATE INDEX IF NOT EXISTS idx_dingtalk_pairings_account " \
        "ON dingtalk_pairings(account_id, id)",
      ]

      record DingtalkPairingRecord,
        id : Int64,
        account_id : String,
        code_hash : String,
        salt : String,
        agent_id : String,
        status : String,
        failed_attempts : Int32,
        max_attempts : Int32,
        rate_window_started_ms : Int64,
        rate_window_attempts : Int32,
        expires_at_ms : Int64,
        created_at_ms : Int64,
        updated_at_ms : Int64,
        terminal_at_ms : Int64?

      class DingtalkPairingStore
        Log = ::Sebas::Log.for("store.dingtalk.pairing")

        STATUSES          = %w[active used superseded expired exhausted]
        TERMINAL_STATUSES = %w[used superseded expired exhausted]
        SELECT_COLUMNS    = "id, account_id, code_hash, salt, agent_id, status, " \
                            "failed_attempts, max_attempts, rate_window_started_ms, " \
                            "rate_window_attempts, expires_at_ms, created_at_ms, " \
                            "updated_at_ms, terminal_at_ms"

        getter db : ::DB::Database

        def initialize(@db : ::DB::Database)
          ensure_runtime_schema
        end

        def self.ensure_runtime_schema(db : ::DB::Database) : Nil
          DINGTALK_PAIRING_SCHEMA.each { |stmt| db.exec(stmt) }
        end

        def ensure_runtime_schema : Nil
          self.class.ensure_runtime_schema(@db)
        end

        # 生成/重发：同一事务把旧 active 置 superseded 再插新 active。
        # 部分唯一索引保证任何路径都至多一条 active。
        def create_active(account_id : String, code_hash : String, salt : String,
                          agent_id : String, max_attempts : Int32,
                          expires_at_ms : Int64, now_ms : Int64) : Int64
          new_id = 0_i64
          @db.transaction do |tx|
            tx.connection.exec(
              "UPDATE dingtalk_pairings SET status = 'superseded', terminal_at_ms = ?, " \
              "updated_at_ms = ? WHERE account_id = ? AND status = 'active'",
              now_ms, now_ms, account_id)
            tx.connection.exec(
              "INSERT INTO dingtalk_pairings(account_id, code_hash, salt, agent_id, " \
              "status, failed_attempts, max_attempts, rate_window_started_ms, " \
              "rate_window_attempts, expires_at_ms, created_at_ms, updated_at_ms) " \
              "VALUES(?, ?, ?, ?, 'active', 0, ?, ?, 0, ?, ?, ?)",
              account_id, code_hash, salt, agent_id, max_attempts, now_ms,
              expires_at_ms, now_ms, now_ms)
            tx.connection.query("SELECT last_insert_rowid()") do |result_set|
              result_set.each { new_id = result_set.read(Int64) }
            end
          end
          new_id
        end

        def active_for(account_id : String) : DingtalkPairingRecord?
          @db.query(
            "SELECT #{SELECT_COLUMNS} FROM dingtalk_pairings " \
            "WHERE account_id = ? AND status = 'active' ORDER BY id DESC LIMIT 1",
            account_id) do |result_set|
            result_set.each { return read_record(result_set) }
          end
          nil
        end

        def find(id : Int64) : DingtalkPairingRecord?
          @db.query("SELECT #{SELECT_COLUMNS} FROM dingtalk_pairings WHERE id = ?", id) do |result_set|
            result_set.each { return read_record(result_set) }
          end
          nil
        end

        # 该账号历史记录（含已消费/作废）：用于配对后仍拒绝旧码进入 Bus。
        def records_for(account_id : String) : Array(DingtalkPairingRecord)
          rows = [] of DingtalkPairingRecord
          @db.query(
            "SELECT #{SELECT_COLUMNS} FROM dingtalk_pairings " \
            "WHERE account_id = ? ORDER BY id DESC", account_id) do |result_set|
            result_set.each { rows << read_record(result_set) }
          end
          rows
        end

        # 一次性消费：仅 active → used，返回是否由本调用完成转换（防重放/并发）。
        def consume(id : Int64, now_ms : Int64) : Bool
          changed = @db.exec(
            "UPDATE dingtalk_pairings SET status = 'used', terminal_at_ms = ?, " \
            "updated_at_ms = ? WHERE id = ? AND status = 'active'",
            now_ms, now_ms, id).rows_affected
          changed == 1
        end

        # 超时/超限等终态：仅 active → 指定终态。
        def invalidate(id : Int64, status : String, now_ms : Int64) : Bool
          unless TERMINAL_STATUSES.includes?(status)
            raise ArgumentError.new("invalid terminal pairing status: #{status}")
          end
          changed = @db.exec(
            "UPDATE dingtalk_pairings SET status = ?, terminal_at_ms = ?, updated_at_ms = ? " \
            "WHERE id = ? AND status = 'active'", status, now_ms, now_ms, id).rows_affected
          changed == 1
        end

        # 错码/限速窗口进度落库；仅 active 行可更新。
        def update_attempt(id : Int64, failed_attempts : Int32, rate_window_started_ms : Int64,
                           rate_window_attempts : Int32, status : String, terminal_at_ms : Int64?,
                           now_ms : Int64) : Bool
          unless STATUSES.includes?(status)
            raise ArgumentError.new("invalid pairing status: #{status}")
          end
          changed = @db.exec(
            "UPDATE dingtalk_pairings SET failed_attempts = ?, rate_window_started_ms = ?, " \
            "rate_window_attempts = ?, status = ?, terminal_at_ms = ?, updated_at_ms = ? " \
            "WHERE id = ? AND status = 'active'",
            failed_attempts, rate_window_started_ms, rate_window_attempts,
            status, terminal_at_ms, now_ms, id).rows_affected
          changed == 1
        end

        private def read_record(rs : ::DB::ResultSet) : DingtalkPairingRecord
          DingtalkPairingRecord.new(
            id: rs.read(Int64),
            account_id: rs.read(String),
            code_hash: rs.read(String),
            salt: rs.read(String),
            agent_id: rs.read(String),
            status: rs.read(String),
            failed_attempts: rs.read(Int32),
            max_attempts: rs.read(Int32),
            rate_window_started_ms: rs.read(Int64),
            rate_window_attempts: rs.read(Int32),
            expires_at_ms: rs.read(Int64),
            created_at_ms: rs.read(Int64),
            updated_at_ms: rs.read(Int64),
            terminal_at_ms: rs.read(Int64?),
          )
        end
      end
    end
  end
end
