# 钉钉 Stream 运行时仓储（M10.3-WP2 #888；dingtalk-channel-onboarding.md
# §6、§8）。
#
# 独立的运行时表，按 QQ 渠道先例不触碰 store.cr 的全局 MIGRATIONS（避免
# ameba 对既有 heredoc 数组的误报）；适配器 start 时幂等 ensure_runtime_schema。
#
# - `msgId` / event_id UNIQUE 兜底去重（event_id = dingtalk:<account>:<msgId>）。
# - 原始消息保留 7 天；`sessionWebhook` 不进 raw/DB，只加密存 vault，按平台
#   `sessionWebhookExpiredTime` 或账号删除清理。
require "json"
require "../../log"
require "../keys/vault"
require "./store"

module Sebas
  module Platform
    module Store
      DINGTALK_RUNTIME_SCHEMA = [
        "CREATE TABLE IF NOT EXISTS dingtalk_inbox (" \
        "id INTEGER PRIMARY KEY AUTOINCREMENT, account_id TEXT NOT NULL, " \
        "event_id TEXT NOT NULL UNIQUE, msg_id TEXT NOT NULL, peer TEXT NOT NULL, " \
        "chat_type TEXT NOT NULL, conversation_id TEXT NOT NULL, " \
        "conversation_type INTEGER NOT NULL CHECK (conversation_type IN (1,2)), " \
        "sender_staff_id TEXT NOT NULL, sender_corp_id TEXT, sender_nick TEXT, " \
        "robot_code TEXT, content TEXT NOT NULL, raw TEXT NOT NULL, " \
        "session_webhook_expired_time INTEGER, " \
        "webhook_present INTEGER NOT NULL DEFAULT 0, " \
        "dispatched INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, " \
        "created_at_ms INTEGER NOT NULL)",
        "CREATE INDEX IF NOT EXISTS idx_dingtalk_inbox_pending " \
        "ON dingtalk_inbox(account_id, dispatched, id)",
        "CREATE INDEX IF NOT EXISTS idx_dingtalk_inbox_webhook_expiry " \
        "ON dingtalk_inbox(webhook_present, session_webhook_expired_time)",
        "CREATE INDEX IF NOT EXISTS idx_dingtalk_inbox_created " \
        "ON dingtalk_inbox(account_id, created_at_ms)",
      ]

      # 入库请求（归一后的字段 + 本次回调的 sessionWebhook）。
      record DingtalkIncoming,
        account_id : String,
        event_id : String,
        msg_id : String,
        peer : String,
        chat_type : String,
        conversation_id : String,
        conversation_type : Int32,
        sender_staff_id : String,
        sender_corp_id : String?,
        sender_nick : String?,
        robot_code : String?,
        content : String,
        raw : String,
        session_webhook : String?,
        session_webhook_expired_time : Int64?

      record DingtalkInboxRow,
        event_id : String,
        msg_id : String,
        peer : String,
        chat_type : String,
        conversation_id : String,
        conversation_type : Int32,
        sender_staff_id : String,
        sender_corp_id : String?,
        sender_nick : String?,
        robot_code : String?,
        content : String,
        raw : String,
        session_webhook_expired_time : Int64?,
        dispatched : Int32

      class DingtalkStore
        Log                = ::Sebas::Log.for("store.dingtalk")
        WEBHOOK_KEY_PREFIX = "webhook:"
        RETENTION_SECONDS  = 7 * 24 * 3600

        getter db : ::DB::Database

        def initialize(@db : ::DB::Database)
        end

        def self.ensure_runtime_schema(db : ::DB::Database) : Nil
          DINGTALK_RUNTIME_SCHEMA.each { |stmt| db.exec(stmt) }
        end

        def ensure_runtime_schema : Nil
          self.class.ensure_runtime_schema(@db)
        end

        def self.webhook_key(event_id : String) : String
          "#{WEBHOOK_KEY_PREFIX}#{event_id}"
        end

        def incoming_exists?(event_id : String) : Bool
          found = false
          @db.query("SELECT 1 FROM dingtalk_inbox WHERE event_id = ? LIMIT 1", event_id) do |result_set|
            result_set.each { found = true }
          end
          found
        end

        # 落库（同一 SQLite 事务写全部字段，dispatched=0）。event_id 已存在返回
        # false（UNIQUE 兜底去重，不覆盖既有 webhook/vault）；新行返回 true。
        # sessionWebhook 只进加密 vault，raw 中再防御性剔除同名键。
        def incoming_save(entry : DingtalkIncoming,
                          vault : ::Sebas::Platform::Keys::EncryptedFileVault) : Bool
          return false if incoming_exists?(entry.event_id)

          webhook_key : String? = nil
          has_webhook = !entry.session_webhook.to_s.empty?

          begin
            @db.transaction do |tx|
              tx.connection.exec(
                "INSERT INTO dingtalk_inbox(" \
                "account_id, event_id, msg_id, peer, chat_type, conversation_id, " \
                "conversation_type, sender_staff_id, sender_corp_id, sender_nick, " \
                "robot_code, content, raw, session_webhook_expired_time, " \
                "webhook_present, dispatched, created_at, created_at_ms) " \
                "VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)",
                entry.account_id, entry.event_id, entry.msg_id, entry.peer,
                entry.chat_type, entry.conversation_id, entry.conversation_type,
                entry.sender_staff_id, entry.sender_corp_id, entry.sender_nick,
                entry.robot_code, entry.content, sanitize_raw(entry.raw),
                entry.session_webhook_expired_time, has_webhook ? 1 : 0,
                ::Time.utc.to_rfc3339, ::Time.utc.to_unix_ms)
              # vault 与 SQLite 不能共享事务，但把 vault 写放在提交前：写失败
              # 回滚行；崩溃最多留下不可枚举的 orphan 密文，绝不留下无 webhook
              # 的已提交行。重复 event_id 不触碰既有 vault 值。
              if webhook = entry.session_webhook.presence
                key = self.class.webhook_key(entry.event_id)
                vault.set("dingtalk", entry.account_id, key, webhook)
                webhook_key = key
              end
            end
            true
          rescue ex
            # 仅清理本次新写的 orphan webhook；已有同 event_id 的 vault 值不能动。
            if webhook_key && !incoming_exists?(entry.event_id)
              begin
                vault.delete("dingtalk", entry.account_id, webhook_key)
              rescue
                Log.warn { "dingtalk store rollback webhook cleanup failed (event=#{entry.event_id})" }
              end
            end
            raise ex unless unique_conflict?(ex)
            false
          end
        end

        # 启动/运行期补投扫描：未确认（dispatched=0）行，按入库顺序有界返回。
        def incoming_unpublished(account_id : String, limit : Int32 = 100) : Array(DingtalkInboxRow)
          select_rows(
            "SELECT event_id, msg_id, peer, chat_type, conversation_id, " \
            "conversation_type, sender_staff_id, sender_corp_id, sender_nick, " \
            "robot_code, content, raw, session_webhook_expired_time, dispatched " \
            "FROM dingtalk_inbox WHERE account_id = ? AND dispatched = 0 " \
            "ORDER BY id LIMIT ?", account_id, limit)
        end

        def incoming_find(account_id : String, event_id : String) : DingtalkInboxRow?
          select_rows(
            "SELECT event_id, msg_id, peer, chat_type, conversation_id, " \
            "conversation_type, sender_staff_id, sender_corp_id, sender_nick, " \
            "robot_code, content, raw, session_webhook_expired_time, dispatched " \
            "FROM dingtalk_inbox WHERE account_id = ? AND event_id = ? LIMIT 1",
            account_id, event_id).first?
        end

        def incoming_mark_dispatched(event_id : String) : Nil
          @db.exec("UPDATE dingtalk_inbox SET dispatched = 1 WHERE event_id = ?", event_id)
        end

        # 仅当该行存有 webhook 且仍在有效期内时返回（WP3 回复上下文入口）。
        def incoming_webhook(account_id : String, event_id : String,
                             vault : ::Sebas::Platform::Keys::EncryptedFileVault,
                             now_ms : Int64 = ::Time.utc.to_unix_ms) : String?
          present = false
          expires_at : Int64? = nil
          @db.query(
            "SELECT webhook_present, session_webhook_expired_time FROM dingtalk_inbox " \
            "WHERE account_id = ? AND event_id = ? LIMIT 1", account_id, event_id) do |result_set|
            result_set.each do
              present = result_set.read(Int32) == 1
              expires_at = result_set.read(Int64?)
            end
          end
          return unless present
          expires = expires_at
          return if expires && expires <= now_ms
          vault.get("dingtalk", account_id, self.class.webhook_key(event_id))
        end

        # 保留策略（§8）：原始 inbox 7 天；webhook 随平台过期时间清理；
        # 未决行在保留期内保留供重放。返回 {删除 inbox 行数, 清理 webhook 数}。
        def retention_sweep(now : ::Time,
                            vault : ::Sebas::Platform::Keys::EncryptedFileVault,
                            retention_seconds : Int32 = RETENTION_SECONDS) : {Int32, Int32}
          now_ms = now.to_unix_ms
          cutoff_ms = now_ms - retention_seconds.to_i64 * 1000
          cleared_webhooks = 0
          deleted_rows = 0

          expired = [] of {String, String}
          @db.query(
            "SELECT account_id, event_id FROM dingtalk_inbox " \
            "WHERE webhook_present = 1 AND session_webhook_expired_time IS NOT NULL " \
            "AND session_webhook_expired_time <= ?", now_ms) do |result_set|
            result_set.each { expired << {result_set.read(String), result_set.read(String)} }
          end
          expired.each do |account_id, event_id|
            begin
              vault.delete("dingtalk", account_id, self.class.webhook_key(event_id))
            rescue ex
              # 清理失败保留 webhook_present=1，下次 sweep 重试；不能删标记后
              # 把密文永久遗留在 vault。
              Log.warn { "dingtalk retention webhook delete failed (event=#{event_id}): #{ex.class.name}" }
              next
            end
            @db.exec("UPDATE dingtalk_inbox SET webhook_present = 0 WHERE event_id = ?", event_id)
            cleared_webhooks += 1
          end

          old_rows = [] of {String, String, Int32}
          @db.query(
            "SELECT account_id, event_id, webhook_present FROM dingtalk_inbox " \
            "WHERE created_at_ms <= ?", cutoff_ms) do |result_set|
            result_set.each { old_rows << {result_set.read(String), result_set.read(String), result_set.read(Int32)} }
          end
          old_rows.each do |account_id, event_id, present|
            if present == 1
              begin
                vault.delete("dingtalk", account_id, self.class.webhook_key(event_id))
              rescue ex
                # vault 删除失败时保留 inbox 行（含 webhook_present 标记），
                # 下次 sweep 仍能定位并重试，绝不留下无引用的密文。
                Log.warn { "dingtalk retention webhook delete failed (event=#{event_id}): #{ex.class.name}" }
                next
              end
            end
            @db.exec("DELETE FROM dingtalk_inbox WHERE event_id = ?", event_id)
            deleted_rows += 1
          end
          {deleted_rows, cleared_webhooks}
        end

        # 账号删除即时清理（§8）：先清 vault webhook，再删 inbox 行。
        def delete_account(account_id : String,
                           vault : ::Sebas::Platform::Keys::EncryptedFileVault) : Nil
          events = [] of {String, Int32}
          @db.query(
            "SELECT event_id, webhook_present FROM dingtalk_inbox WHERE account_id = ?",
            account_id) do |result_set|
            result_set.each { events << {result_set.read(String), result_set.read(Int32)} }
          end
          failed = false
          events.each do |event_id, present|
            next unless present == 1
            begin
              vault.delete("dingtalk", account_id, self.class.webhook_key(event_id))
            rescue ex
              Log.warn { "dingtalk delete account webhook failed (event=#{event_id}): #{ex.class.name}" }
              failed = true
            end
          end
          # 任一 webhook 未清成功就不删 inbox 行/引用，保留重试线索。
          @db.exec("DELETE FROM dingtalk_inbox WHERE account_id = ?", account_id) unless failed
        end

        private def select_rows(sql : String, *args) : Array(DingtalkInboxRow)
          rows = [] of DingtalkInboxRow
          @db.query(sql, *args) do |result_set|
            result_set.each do
              rows << DingtalkInboxRow.new(
                event_id: result_set.read(String),
                msg_id: result_set.read(String),
                peer: result_set.read(String),
                chat_type: result_set.read(String),
                conversation_id: result_set.read(String),
                conversation_type: result_set.read(Int32),
                sender_staff_id: result_set.read(String),
                sender_corp_id: result_set.read(String?),
                sender_nick: result_set.read(String?),
                robot_code: result_set.read(String?),
                content: result_set.read(String),
                raw: result_set.read(String),
                session_webhook_expired_time: result_set.read(Int64?),
                dispatched: result_set.read(Int32),
              )
            end
          end
          rows
        end

        # 防御性脱敏：绝不把 sessionWebhook 写进 SQLite raw 列。非 JSON 对象
        # 或解析失败 fail-closed 抛 ArgumentError（调用方回滚事务、不落半行）。
        private def sanitize_raw(raw : String) : String
          parsed = JSON.parse(raw)
          raise ArgumentError.new("dingtalk raw must be a JSON object") unless parsed.as_h?
          sanitized = strip_session_webhooks(parsed)
          sanitized.to_json
        rescue ::JSON::ParseException
          raise ArgumentError.new("dingtalk raw invalid JSON")
        end

        # 递归剔除 sessionWebhook（顶层协议字段 + 防御性嵌套），确保任何路径
        # 都不会把回复密钥写进明文 raw。
        private def strip_session_webhooks(node : ::JSON::Any) : ::JSON::Any
          if hash = node.as_h?
            clean = {} of String => ::JSON::Any
            hash.each do |key, value|
              next if key == "sessionWebhook"
              clean[key] = strip_session_webhooks(value)
            end
            return ::JSON::Any.new(clean)
          end
          if array = node.as_a?
            return ::JSON::Any.new(array.map { |item| strip_session_webhooks(item) })
          end
          node
        end

        private def unique_conflict?(ex : ::Exception) : Bool
          message = (ex.message || "").downcase
          message.includes?("unique")
        end
      end
    end
  end
end
