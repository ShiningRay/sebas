# 微信运行时仓储（M10.2-WP4 #878；weixin-qqbot-telegram-channel-onboarding.md
# §5.2/§5.3/§7）。
#
# v21 四件（渠道隔离，契约 §7 表）：
# - `weixin_cursor`：每账号 `get_updates_buf`（不透明完整上下文，原样回传）。
# - `weixin_inbox`：原始消息 + `dispatched` 落库闸——同一 SQLite 事务保存原始
#   消息、新游标与 `dispatched=false`；提交后发布 Bus；消费者确认后置 1。
#   落库前崩溃（游标未进）→ 重放；落库后未发布/发布后未确认（dispatched=0）
#   → 启动补投。`event_id` UNIQUE 兜底去重。
# - `weixin_context`：回复上下文的**非秘密**部分（peer/run_id/last_used_at）；
#   `context_token` 实体经 EncryptedFileVault 按 (weixin, account, ctx:<event_id>)
#   加密持久化（§7「按 event 加密持久化」），自最后使用起 24 小时过期。
# - `weixin_outbox`：per-chunk 出站簿，UNIQUE(idempotency_key, chunk_index)；
#   status ∈ pending/sent/unknown/failed——未知态不盲重发；终态保留 7 天。
#
# 保留策略（§7）：原始 inbox 7 天、context token 24 小时（自最后使用）、终态
# outbox 7 天；未决 outbox 不清；删除账号立即清理全部。
require "json"

module Sebas
  module Platform
    module Store
      # 微信 v21 建表（幂等；追加版本禁改既有语句 §6.6）。
      WEIXIN_RUNTIME_SCHEMA_V21 = [
        <<-SQL,
        CREATE TABLE IF NOT EXISTS weixin_cursor (
          account_id TEXT PRIMARY KEY,
          buf        TEXT NOT NULL DEFAULT '',
          updated_at TEXT NOT NULL
        )
        SQL
        <<-SQL,
        CREATE TABLE IF NOT EXISTS weixin_inbox (
          id         INTEGER PRIMARY KEY AUTOINCREMENT,
          account_id TEXT NOT NULL,
          event_id   TEXT NOT NULL UNIQUE,
          raw        TEXT NOT NULL,
          dispatched INTEGER NOT NULL DEFAULT 0,
          created_at TEXT NOT NULL
        )
        SQL
        <<-SQL,
        CREATE INDEX IF NOT EXISTS idx_weixin_inbox_pending
          ON weixin_inbox(account_id, dispatched, created_at)
        SQL
        <<-SQL,
        CREATE TABLE IF NOT EXISTS weixin_context (
          event_id     TEXT PRIMARY KEY,
          account_id   TEXT NOT NULL,
          peer         TEXT NOT NULL,
          run_id       TEXT,
          last_used_at TEXT NOT NULL
        )
        SQL
        <<-SQL,
        CREATE INDEX IF NOT EXISTS idx_weixin_context_lru
          ON weixin_context(account_id, last_used_at)
        SQL
        <<-SQL,
        CREATE TABLE IF NOT EXISTS weixin_outbox (
          id              INTEGER PRIMARY KEY AUTOINCREMENT,
          idempotency_key TEXT NOT NULL,
          chunk_index     INTEGER NOT NULL,
          client_id       TEXT NOT NULL,
          content         TEXT NOT NULL,
          ctx_event_id    TEXT,
          status          TEXT NOT NULL DEFAULT 'pending',
          created_at      TEXT NOT NULL,
          updated_at      TEXT NOT NULL,
          UNIQUE(idempotency_key, chunk_index)
        )
        SQL
        <<-SQL,
        CREATE INDEX IF NOT EXISTS idx_weixin_outbox_pending
          ON weixin_outbox(status, created_at)
        SQL
      ]

      # 微信运行时仓储方法（Store include；调用方持 @db/@clock 形状同域）。
      module WeixinStoreMethods
        # 单轮入库（§5.2 写入顺序 1）：同一事务保存原始消息、新游标、
        # dispatched=0。`entries` 每项 = {event_id, message_id, raw}。
        # 返回新入库（未处理过）的 event_id 列表——重复 event_id 跳过
        # （UNIQUE 兜底），调用方只发布新行。
        def weixin_save_incoming(account_id : String, buf : String,
                                 entries : Array({String, String})) : Array(String)
          now = ::Time.utc.to_rfc3339
          accepted = [] of String
          @db.transaction do |tx|
            tx.connection.exec(
              "INSERT INTO weixin_cursor(account_id, buf, updated_at) VALUES(?, ?, ?) " \
              "ON CONFLICT(account_id) DO UPDATE SET buf = excluded.buf, updated_at = excluded.updated_at",
              account_id, buf, now)
            entries.each do |entry|
              begin
                tx.connection.exec(
                  "INSERT INTO weixin_inbox(account_id, event_id, raw, dispatched, created_at) " \
                  "VALUES(?, ?, ?, 0, ?)",
                  account_id, entry[0], entry[1], now)
                accepted << entry[0]
              rescue ex
                # UNIQUE 冲突 = 重复投递：吞掉（兜底去重），其它错误上抛回滚。
                raise ex unless entry_duplicated?(tx.connection, ex)
              end
            end
          end
          accepted
        rescue ex
          Log.error(exception: ex) { "weixin save_incoming failed (account=#{account_id})" }
          raise ex
        end

        private def entry_duplicated?(conn, ex) : Bool
          msg = ex.message || ""
          msg.includes?("UNIQUE") || msg.includes?("unique")
        end

        # 消费者确认（§5.2 写入顺序 3）：置 dispatched=1。
        def weixin_mark_dispatched(event_id : String) : Nil
          @db.exec("UPDATE weixin_inbox SET dispatched = 1 WHERE event_id = ?", event_id)
        end

        # 补投扫描（启动与运行期）：未确认（dispatched=0）行，含三类崩溃窗口
        # 中的「落库后未发布」「发布后未确认」。返回原始 JSON 文本。
        def weixin_unpublished(account_id : String, limit : Int32 = 100) : Array(WeixinInboxRow)
          rows = [] of WeixinInboxRow
          @db.query(
            "SELECT event_id, raw, created_at FROM weixin_inbox " \
            "WHERE account_id = ? AND dispatched = 0 ORDER BY id LIMIT ?",
            account_id, limit) do |rs|
            rs.each do
              rows << WeixinInboxRow.new(rs.read(String), rs.read(String), rs.read(String))
            end
          end
          rows
        end

        record WeixinInboxRow, event_id : String, raw : String, created_at : String

        # ---- 游标 ----

        def weixin_cursor(account_id : String) : String
          row = nil
          @db.query("SELECT buf FROM weixin_cursor WHERE account_id = ?", account_id) do |rs|
            rs.each { row = rs.read(String) }
          end
          row || ""
        end

        # ---- 回复上下文（token 实体在 vault，此处存非秘密索引）----

        def weixin_context_save(event_id : String, account_id : String, peer : String,
                                run_id : String?, now : ::Time) : Nil
          @db.exec(
            "INSERT INTO weixin_context(event_id, account_id, peer, run_id, last_used_at) " \
            "VALUES(?, ?, ?, ?, ?) " \
            "ON CONFLICT(event_id) DO UPDATE SET peer = excluded.peer, " \
            "run_id = excluded.run_id, last_used_at = excluded.last_used_at",
            event_id, account_id, peer, run_id, now.to_rfc3339)
        end

        record WeixinContext, peer : String, run_id : String?, account_id : String

        # 取回上下文（sender 按 event_id 读）：命中即触碰 LRU。
        def weixin_context_find(event_id : String, now : ::Time) : WeixinContext?
          row = nil
          @db.query(
            "SELECT peer, run_id, account_id FROM weixin_context WHERE event_id = ?",
            event_id) do |rs|
            rs.each do
              row = WeixinContext.new(rs.read(String), rs.read(String?), rs.read(String))
            end
          end
          if row
            @db.exec("UPDATE weixin_context SET last_used_at = ? WHERE event_id = ?",
              now.to_rfc3339, event_id)
          end
          row
        end

        # ---- per-chunk outbox（未知态不盲重发）----

        # 入簿：UNIQUE(idempotency_key, chunk_index) 兜底——重放进簿返回 false
        # （已存在即不重复发送）。
        def weixin_outbox_enqueue(idempotency_key : String, chunk_index : Int32,
                                  client_id : String, content : String, ctx_event_id : String?,
                                  now : ::Time) : Bool
          @db.exec(
            "INSERT INTO weixin_outbox(idempotency_key, chunk_index, client_id, content, " \
            "ctx_event_id, status, created_at, updated_at) VALUES(?, ?, ?, ?, ?, 'pending', ?, ?)",
            idempotency_key, chunk_index, client_id, content, ctx_event_id, now.to_rfc3339, now.to_rfc3339)
          true
        rescue ex
          msg = ex.message || ""
          raise ex unless msg.includes?("UNIQUE") || msg.includes?("unique")
          false
        end

        record WeixinOutboxRow, id : Int64, idempotency_key : String, chunk_index : Int32,
          client_id : String, content : String, status : String, ctx_event_id : String?

        # 未决出站（pending）：启动补投与重试扫描。
        def weixin_outbox_pending(limit : Int32 = 100) : Array(WeixinOutboxRow)
          rows = [] of WeixinOutboxRow
          @db.query(
            "SELECT id, idempotency_key, chunk_index, client_id, content, status, ctx_event_id " \
            "FROM weixin_outbox WHERE status = 'pending' ORDER BY id LIMIT ?",
            limit) do |rs|
            rs.each do
              rows << WeixinOutboxRow.new(rs.read(Int64), rs.read(String), rs.read(Int32),
                rs.read(String), rs.read(String), rs.read(String), rs.read(String))
            end
          end
          rows
        end

        # 状态收口：sent（平台确认）/ unknown（响应丢失——未知态不盲重发，等
        # 人工或对账）/ failed（确定性拒绝）。仅 pending 可迁移。
        def weixin_outbox_settle(id : Int64, status : String) : Nil
          unless {"sent", "unknown", "failed"}.includes?(status)
            raise ArgumentError.new("weixin outbox status must be sent/unknown/failed")
          end
          @db.exec(
            "UPDATE weixin_outbox SET status = ?, updated_at = ? " \
            "WHERE id = ? AND status = 'pending'",
            status, ::Time.utc.to_rfc3339, id)
        end

        # ---- 保留策略（§7：7 天 inbox / 24h token LRU / 终态 outbox 7 天）----

        def weixin_retention_sweep(now : ::Time, vault : ::Sebas::Platform::Keys::EncryptedFileVault) : Nil
          inbox_cutoff = (now - 7.days).to_rfc3339
          outbox_cutoff = (now - 7.days).to_rfc3339
          lru_cutoff = (now - 24.hours).to_rfc3339
          # 过期 context：先删 vault 加密条目再删索引行
          expired = [] of {String, String}
          @db.query(
            "SELECT event_id, account_id FROM weixin_context WHERE last_used_at < ?",
            lru_cutoff) do |rs|
            rs.each { expired << {rs.read(String), rs.read(String)} }
          end
          expired.each do |event_id, account_id|
            vault.delete("weixin", account_id, "ctx:#{event_id}")
          rescue ex
            Log.warn { "weixin retention: vault ctx delete failed (#{event_id}): #{ex.message}" }
          end
          @db.exec("DELETE FROM weixin_context WHERE last_used_at < ?", lru_cutoff)
          @db.exec("DELETE FROM weixin_inbox WHERE created_at < ?", inbox_cutoff)
          @db.exec(
            "DELETE FROM weixin_outbox WHERE status IN ('sent', 'failed', 'unknown') " \
            "AND updated_at < ?", outbox_cutoff)
        end

        # 删除账号立即清理（§7）：三表全清 + 该账号全部 ctx vault 条目。
        def weixin_delete_account(account_id : String,
                                  vault : ::Sebas::Platform::Keys::EncryptedFileVault) : Nil
          pending_ctx = [] of {String, String}
          @db.query(
            "SELECT event_id, account_id FROM weixin_context WHERE account_id = ?",
            account_id) do |rs|
            rs.each { pending_ctx << {rs.read(String), rs.read(String)} }
          end
          pending_ctx.each do |event_id, acct|
            vault.delete("weixin", acct, "ctx:#{event_id}")
          rescue ex
            Log.warn { "weixin delete: vault ctx delete failed (#{event_id}): #{ex.message}" }
          end
          @db.exec("DELETE FROM weixin_cursor WHERE account_id = ?", account_id)
          @db.exec("DELETE FROM weixin_inbox WHERE account_id = ?", account_id)
          @db.exec("DELETE FROM weixin_context WHERE account_id = ?", account_id)
          @db.exec("DELETE FROM weixin_outbox WHERE idempotency_key LIKE ?", "weixin:#{account_id}:%")
        end
      end
    end
  end
end
