# Telegram manager bot 运行时仓储（M10.2-WP7 #881；
# weixin-qqbot-telegram-channel-onboarding.md §6.5/§7）。
#
# 四件：manager getUpdates offset（崩溃恢复）、attempt（按
# manager_account_id + owner_user_id 单活跃——部分 UNIQUE 索引兜底）、
# 已处理 managed_bot update id（重放去重）、token 版本（轮换审计）。
#
# DDL 不进 store.cr 全局 MIGRATIONS（#879 实测：触碰 store.cr 即触发本地
# ameba 解析漂移；CI Linux 不受影响）。建表唯一路径：
# TelegramManagerStore.ensure_runtime_schema（幂等），listener/probe/spec
# 各自调用。
module Sebas
  module Platform
    module Store
      TELEGRAM_MANAGER_SCHEMA_V23 = [
        "CREATE TABLE IF NOT EXISTS telegram_manager_offset (account_id TEXT PRIMARY KEY, offset INTEGER NOT NULL DEFAULT 0, updated_at TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS telegram_manager_attempts (id TEXT PRIMARY KEY, manager_account_id TEXT NOT NULL, owner_user_id INTEGER NOT NULL, status TEXT NOT NULL DEFAULT 'waiting', suggested_username TEXT NOT NULL DEFAULT '', display_name TEXT NOT NULL DEFAULT '', bot_id TEXT, bot_username TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL)",
        "CREATE UNIQUE INDEX IF NOT EXISTS idx_tg_manager_attempts_single_active ON telegram_manager_attempts(manager_account_id, owner_user_id) WHERE status IN ('waiting','claiming','authorized')",
        "CREATE TABLE IF NOT EXISTS telegram_manager_handled (update_id INTEGER PRIMARY KEY, manager_account_id TEXT NOT NULL, handled_at TEXT NOT NULL)",
        "CREATE TABLE IF NOT EXISTS telegram_manager_isolated (id INTEGER PRIMARY KEY AUTOINCREMENT, manager_account_id TEXT NOT NULL, update_id INTEGER, owner_user_id INTEGER, reason TEXT NOT NULL, created_at TEXT NOT NULL)",
      ]

      record ManagerAttempt, id : String, owner_user_id : Int64, status : String,
        suggested_username : String, display_name : String, bot_id : String?, bot_username : String?

      class TelegramManagerStore
        getter db : ::DB::Database

        def initialize(@db : ::DB::Database)
        end

        # 幂等建表（listener spawn 与 spec 独立构造前调用）。
        def self.ensure_runtime_schema(db : ::DB::Database) : Nil
          TELEGRAM_MANAGER_SCHEMA_V23.each { |stmt| db.exec(stmt) }
        end

        # ---- offset（getUpdates 崩溃恢复）----

        def offset_save(manager_account_id : String, offset : Int64) : Nil
          @db.exec(
            "INSERT INTO telegram_manager_offset(account_id, offset, updated_at) " \
            "VALUES(?, ?, ?) ON CONFLICT(account_id) DO UPDATE SET " \
            "offset = excluded.offset, updated_at = excluded.updated_at",
            manager_account_id, offset, ::Time.utc.to_rfc3339)
        end

        def offset_find(manager_account_id : String) : Int64
          @db.query_one?("SELECT offset FROM telegram_manager_offset WHERE account_id = ?",
            manager_account_id, as: Int64) || 0_i64
        end

        # ---- attempt（单活跃由部分 UNIQUE 索引兜底）----

        # 新建 attempt；同 manager+owner 已有活跃 attempt 时返回 nil（调用方
        # 报「单活跃」错误，提示先取消旧 attempt）。
        def attempt_create(id : String, manager_account_id : String, owner_user_id : Int64,
                           suggested_username : String, display_name : String) : ManagerAttempt?
          @db.exec(
            "INSERT INTO telegram_manager_attempts(id, manager_account_id, owner_user_id, status, suggested_username, display_name, created_at, updated_at) " \
            "VALUES(?, ?, ?, 'waiting', ?, ?, ?, ?)",
            id, manager_account_id, owner_user_id, suggested_username, display_name,
            ::Time.utc.to_rfc3339, ::Time.utc.to_rfc3339)
          ManagerAttempt.new(id, owner_user_id, "waiting", suggested_username, display_name, nil, nil)
        rescue ::DB::Error | ::SQLite3::Exception
          # 部分索引 UNIQUE 冲突（单活跃）或其它落库失败都归「不能新建」，
          # 调用方统一回执「每 owner 单活跃，先取消旧 attempt」。
          nil
        end

        def attempt_find(id : String) : ManagerAttempt?
          row = @db.query_one?("SELECT id, owner_user_id, status, suggested_username, display_name, bot_id, bot_username " \
                               "FROM telegram_manager_attempts WHERE id = ?",
            id, as: {String, Int64, String, String, String, String?, String?})
          row ? ManagerAttempt.new(row[0], row[1], row[2], row[3], row[4], row[5], row[6]) : nil
        end

        def attempt_active_for(manager_account_id : String, owner_user_id : Int64) : ManagerAttempt?
          row = @db.query_one?("SELECT id, owner_user_id, status, suggested_username, display_name, bot_id, bot_username " \
                               "FROM telegram_manager_attempts WHERE manager_account_id = ? AND owner_user_id = ? " \
                               "AND status IN ('waiting','claiming','authorized') ORDER BY created_at DESC LIMIT 1",
            manager_account_id, owner_user_id, as: {String, Int64, String, String, String, String?, String?})
          row ? ManagerAttempt.new(row[0], row[1], row[2], row[3], row[4], row[5], row[6]) : nil
        end

        def attempt_set_status(id : String, status : String) : Nil
          @db.exec("UPDATE telegram_manager_attempts SET status = ?, updated_at = ? WHERE id = ?",
            status, ::Time.utc.to_rfc3339, id)
        end

        # claim 成功：回填 bot 身份与凭据就绪标记（token 不入库——vault 唯一家）。
        def attempt_claim(id : String, bot_id : String, bot_username : String) : Nil
          @db.exec("UPDATE telegram_manager_attempts SET status = 'authorized', bot_id = ?, bot_username = ?, updated_at = ? WHERE id = ?",
            bot_id, bot_username, ::Time.utc.to_rfc3339, id)
        end

        # ---- handled（managed_bot update 重放去重）----

        # 已处理返回 false（重复）；首次登记返回 true。
        def handled_mark(manager_account_id : String, update_id : Int64) : Bool
          @db.exec("INSERT OR IGNORE INTO telegram_manager_handled(update_id, manager_account_id, handled_at) VALUES(?, ?, ?)",
            update_id, manager_account_id, ::Time.utc.to_rfc3339)
          @db.query_one("SELECT changes() FROM telegram_manager_handled", as: Int64) == 1
        end

        # ---- 隔离审计（非 owner / 无 attempt / 多 attempt / 错误账号）----

        def isolated_log(manager_account_id : String, update_id : Int64?, owner_user_id : Int64?, reason : String) : Nil
          @db.exec("INSERT INTO telegram_manager_isolated(manager_account_id, update_id, owner_user_id, reason, created_at) VALUES(?, ?, ?, ?, ?)",
            manager_account_id, update_id, owner_user_id, reason, ::Time.utc.to_rfc3339)
        end

        def isolated_count(manager_account_id : String) : Int64
          @db.query_one("SELECT COUNT(*) FROM telegram_manager_isolated WHERE manager_account_id = ?",
            manager_account_id, as: Int64)
        end
      end
    end
  end
end
