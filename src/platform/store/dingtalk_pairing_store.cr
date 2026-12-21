# 钉钉 Owner 配对状态与持久化（M10.3-WP4 #890；
# dingtalk-channel-onboarding.md §7.3）。
#
# 配对规则：每账号同时只有一个有效配对；码哈希 bcrypt 存储；一次性（绑定后
# 失效）；错码限次与限速；超限或超时后配对失效需重新生成。
# DDL 住本文件 + ensure_runtime_schema 幂等建表（store.cr 零 diff）。
module Sebas
  module Platform
    module Store
      DINGTALK_PAIRING_SCHEMA_V25 = [
        "CREATE TABLE IF NOT EXISTS dingtalk_pairing (id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, code_hash TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending', sender_staff_id TEXT, failures INTEGER NOT NULL DEFAULT 0, expires_at TEXT NOT NULL, created_at TEXT NOT NULL)",
      ]

      record PairingRow, id : Int32, account_id : String, code_hash : String,
        status : String, sender_staff_id : String?, failures : Int32, expires_at : String

      class DingtalkPairingStore
        getter db : ::DB::Database

        def initialize(@db : ::DB::Database)
        end

        def self.ensure_runtime_schema(db : ::DB::Database) : Nil
          DINGTALK_PAIRING_SCHEMA_V25.each { |stmt| db.exec(stmt) }
        end

        def pairing_create(account_id : String, code_hash : String,
                           expires_at : ::Time) : PairingRow?
          @db.exec("UPDATE dingtalk_pairing SET status = 'expired' WHERE account_id = ? AND status IN ('pending','claimed')", account_id)
          @db.exec(
            "INSERT INTO dingtalk_pairing(account_id, code_hash, status, expires_at, created_at) " \
            "VALUES(?, ?, 'pending', ?, ?)",
            account_id, code_hash, expires_at.to_rfc3339, ::Time.utc.to_rfc3339)
          id = @db.query_one("SELECT id FROM dingtalk_pairing WHERE account_id = ? AND status = 'pending' ORDER BY id DESC LIMIT 1", account_id, as: Int32)
          PairingRow.new(id, account_id, code_hash, "pending", nil, 0, expires_at.to_rfc3339)
        rescue ::DB::Error | ::SQLite3::Exception
          nil
        end

        def pairing_active(account_id : String) : PairingRow?
          row = @db.query_one?(
            "SELECT id, account_id, code_hash, status, sender_staff_id, failures, expires_at " \
            "FROM dingtalk_pairing WHERE account_id = ? AND status = 'pending' ORDER BY id DESC LIMIT 1",
            account_id,
            as: {Int32, String, String, String, String?, Int32, String})
          row ? PairingRow.new(row[0], row[1], row[2], row[3], row[4], row[5], row[6]) : nil
        end

        def pairing_set_bound(id : Int32, sender_staff_id : String) : Nil
          @db.exec("UPDATE dingtalk_pairing SET status = 'bound', sender_staff_id = ? WHERE id = ?",
            sender_staff_id, id)
        end

        def pairing_increment_failures(id : Int32) : Int32
          @db.exec("UPDATE dingtalk_pairing SET failures = failures + 1 WHERE id = ?", id)
          @db.query_one("SELECT failures FROM dingtalk_pairing WHERE id = ?", id, as: Int32)
        end

        def pairing_set_expired(id : Int32) : Nil
          @db.exec("UPDATE dingtalk_pairing SET status = 'expired' WHERE id = ?", id)
        end

        def pairing_bound_sender(account_id : String) : String?
          @db.query_one?("SELECT sender_staff_id FROM dingtalk_pairing " \
                         "WHERE account_id = ? AND status = 'bound' ORDER BY id DESC LIMIT 1",
            account_id, as: String)
        end
      end
    end
  end
end
