# frozen_string_literal: true

# Slack 事件幂等与恢复（M8.1-WP5 #141）：slack_events 先落库变体
# （提案 §5.7「① 先落库 → ② 再 ACK → ③ 再入总线」）。
#
# 契约：
# - Step 1 持久化：event_id 主键 + 账号/渠道去重；INSERT OR IGNORE 冲突不算失败，
#   调用方读该行 dispatched 决定是否重投（崩溃窗口 A：落库后、ACK 前崩溃，连接只会
#   重发 envelope——已被 event_id 吸收；窗口 B：ACK 后、入总线前崩溃，启动扫描补投）；
# - Step 2 ACK：只在持久化成功（含已存在）后调用，绝不提前——先 ACK 再落库会丢
#   进程被杀窗口内的事件；
# - Step 3 入总线后的 dispatched=true 由消费者侧置位（本 module 只提供读写原语）。
#
# DDL 在 store.cr 的迁移 v18（存量库随迁移补表），本文件只承载读写方法。
module Sebas
  module Platform
    module Store
      module SlackStoreMethods
        record SlackEventRow,
          event_id : String, account_id : String, team_id : String?, channel : String,
          ts : String?, user : String?, text : String, raw_payload : String,
          dispatched : Bool, status : String, created_at : String

        # 账号登记（adapter 启动时调用，幂等；当前仅作存在性标记，限流/断线
        # 计数暂不落库——重启后连接自愈，无需跨进程状态）
        def ensure_slack_account(account_id : String) : Nil
          @db.exec("INSERT OR IGNORE INTO slack_accounts (account_id, created_at) VALUES (?, ?)",
            account_id, now)
        end

        # Step 1：落库（dispatched=false）。返回 false = 已存在（event_id 主键冲突），
        # 不视为失败——调用方读该行 dispatched 标记决定是否重投。
        def persist_slack_event(event_id : String, account_id : String, team_id : String?,
                                channel : String, ts : String?, user : String?,
                                text : String, raw_payload : String) : Bool
          rows = @db.exec(
            "INSERT OR IGNORE INTO slack_events " \
            "(event_id, account_id, team_id, channel, ts, user, text, raw_payload, dispatched, status, created_at) " \
            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, 'pending', ?)",
            event_id, account_id, team_id, channel, ts, user, text, raw_payload, now
          ).rows_affected
          rows > 0
        end

        # 该事件是否已投递入总线（Step 3 完成标记）；不存在返回 false。
        def slack_event_dispatched?(event_id : String) : Bool
          @db.query_one?(
            "SELECT dispatched FROM slack_events WHERE event_id = ?", event_id, as: Int64
          ).try(&.!= 0) || false
        end

        def mark_slack_event_dispatched(event_id : String) : Nil
          @db.exec("UPDATE slack_events SET dispatched = 1, status = 'dispatched' WHERE event_id = ?", event_id)
        end

        def mark_slack_event_failed(event_id : String, reason : String) : Nil
          @db.exec("UPDATE slack_events SET status = 'failed' WHERE event_id = ?", event_id)
          Log.warn { "slack event failed (event_id=#{event_id}): #{reason}" }
        end

        # 启动恢复扫描：未投递事件按落库顺序返回（上限保护，单次最多 limit 条，
        # 由调用方循环直至空）。
        def pending_slack_events(account_id : String? = nil, limit : Int32 = 100) : Array(SlackEventRow)
          rows = [] of SlackEventRow
          sql = "SELECT event_id, account_id, team_id, channel, ts, user, text, raw_payload, dispatched, status, created_at " \
                "FROM slack_events WHERE dispatched = 0"
          if account_id
            sql += " AND account_id = ? ORDER BY created_at LIMIT ?"
            @db.query(sql, account_id, limit) do |result_set|
              result_set.each { rows << read_slack_event_row(result_set) }
            end
          else
            sql += " ORDER BY created_at LIMIT ?"
            @db.query(sql, limit) do |result_set|
              result_set.each { rows << read_slack_event_row(result_set) }
            end
          end
          rows
        end

        private def read_slack_event_row(rs : ::DB::ResultSet) : SlackEventRow
          SlackEventRow.new(
            event_id: rs.read(String), account_id: rs.read(String), team_id: rs.read(String?),
            channel: rs.read(String), ts: rs.read(String?), user: rs.read(String?),
            text: rs.read(String), raw_payload: rs.read(String),
            dispatched: rs.read(Int64) != 0, status: rs.read(String), created_at: rs.read(String))
        end
      end
    end
  end
end
