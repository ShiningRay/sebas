require "json"
require "./result"
require "../../platform/store/store"
require "../../platform/bus/conversation_target"
require "../ipc/session_query"

# 会话域命令服务（M9.1-WP1 #677，契约 web-agent-console.md §3.1/§4.2）。
#
# `sessions.list` / `sessions.read` 的校验、缺省值、错误文案与载荷形状原先写在
# IPC handler（`src/admin/ipc/admin_commands.cr`）里；HTTP 要提供同名路由就必须
# 有第二份实现，而验收要求「归档会话拒绝 after_cursor 等语义只有一处实现」。
# 因此把这段逻辑整体搬到这里，IPC 与 HTTP 都只做编解码。
module Sebas
  module Admin
    module Service
      # 会话查询语义。字段读取失败的文案与 IPC 时代逐字一致（既有客户端依赖）。
      module Sessions
        # 缺省 status 为 active+dormant（Q4=A）：archived 必须显式列出，
        # 不传时不用隐式全量兜底。
        DEFAULT_STATUSES = %w[active dormant]

        # 列表项是两路兼容的返回（#429 契约 §4.2 option B）：`sessions` 仍是
        # 旧客户端认识的字符串键数组（未改语义），另加 `entries` 对象数组承载
        # agent_id / kind / status / last_active_at / archived_path。
        def self.list(store : ::Sebas::Platform::Store::Store,
                      params : Hash(String, JSON::Any)) : Result
          begin
            status_filter = ::Sebas::Admin::IPC::SessionFilterParser.parse(params["status"]?, "status",
              ::Sebas::Admin::IPC::SessionFilterParser::STATUSES)
            kind_filter = ::Sebas::Admin::IPC::SessionFilterParser.parse(params["kind"]?, "kind",
              ::Sebas::Admin::IPC::SessionFilterParser::KINDS)
            # agent_id 无固定枚举（agent 可增删），不传 allowed 表 = 任意值可过滤
            agent_filter = ::Sebas::Admin::IPC::SessionFilterParser.parse(params["agent_id"]?, "agent_id", nil)
          rescue ex : ArgumentError
            return Result.invalid(ex.message.to_s)
          end
          # 解析式过滤到查询状态的收敛（#502 review 发现）：
          # - 未传 status → 缺省 active+dormant；
          # - 显式 `*`（includes=nil 且无排除项）→ 不限（含 archived）；
          # - 只给排除项（如 `status=!dormant`）→ 从缺省 active+dormant 出发
          #   减集——archived 仍必须显式点名，不得经排除表达式被静默带出。
          statuses = resolve_statuses(status_filter)
          rows = store.session_query_rows(
            statuses: statuses,
            excluded_statuses: status_filter.try(&.excludes),
            kinds: kind_filter.try(&.includes),
            excluded_kinds: kind_filter.try(&.excludes),
            agent_ids: agent_filter.try(&.includes),
            excluded_agent_ids: agent_filter.try(&.excludes),
          )
          latest = store.latest_transcripts
          Result.ok({
            "sessions" => JSON::Any.new(rows.map { |row| JSON::Any.new(row.session_key) }),
            "entries"  => JSON::Any.new(rows.map { |row| JSON::Any.new(entry_json(row, latest[row.session_key]?)) }),
          })
        end

        # 归档会话（archived_path 非空）从 GC 导出的 JSON 全量回放：
        # 按数组原序、不带 cursor、不写 SQLite；缺失/损坏/越界显式报错。
        def self.read(store : ::Sebas::Platform::Store::Store, data_dir : Path,
                      params : Hash(String, JSON::Any)) : Result
          key = params["session_key"]?.try(&.as_s?) || ""
          row = store.session_query_row(key)
          if archived_path = row.try(&.archived_path)
            return read_archive(archived_path, data_dir, params, key)
          end
          # SQLite 路径：entries 带持久 cursor（transcripts.id），after_cursor
          # 只取更新行（M6.5-WP2 #265，契约 09 §会话查询）。
          after_cursor = params["after_cursor"]?
          cursor : Int64? = nil
          if after_cursor
            # JSON 整数在 Crystal 一律解析为 Int64（`JSON::Any::Type` 无 Int32），
            # 故只认 Int64；其它类型/负数一律拒绝，不静默退化成全量。
            parsed = after_cursor.raw.as?(Int64)
            return Result.invalid("after_cursor must be a non-negative integer") unless parsed && parsed >= 0
            cursor = parsed
          end
          if reason = limit_error(params)
            return Result.invalid(reason)
          end
          rows = store.transcripts(key, cursor)
          # 分页（M9.1-WP4 #680）：`limit` 只约束一次返回的条数与载荷，不改变
          # cursor 语义；`has_more` 为真时给 `next_cursor`，前端拿它续页。
          limit = limit_of(params)
          has_more = limit > 0 && rows.size > limit
          visible = limit > 0 ? rows.first(limit) : rows
          entries = visible.map do |entry|
            row = {cursor: entry.id, created_at: entry.created_at, role: entry.role, content: entry.content}
            if source = entry.source
              row = row.merge({source: JSON.parse(source.to_json), sender: sender_json(source)})
            end
            JSON::Any.new(row.to_json)
          end
          payload = {"entries" => JSON::Any.new(entries), "has_more" => JSON::Any.new(has_more)}
          if has_more && (last = visible.last?)
            payload["next_cursor"] = JSON::Any.new(last.id)
          end
          Result.ok(payload)
        end

        # 归档回放：整份返回，不接受 after_cursor、不受 limit 影响。
        private def self.read_archive(archived_path : String, data_dir : Path,
                                      params : Hash(String, JSON::Any), key : String) : Result
          if params["after_cursor"]?
            return Result.invalid("after_cursor is not accepted for archived session #{key} (archive replay is full-only)")
          end
          begin
            entries = ::Sebas::Admin::IPC::SessionArchive.replay(archived_path, data_dir)
          rescue ex : ::Sebas::Admin::IPC::ArchiveUnavailable
            return Result.invalid(ex.message.to_s)
          end
          Result.ok({"entries" => JSON::Any.new(entries), "has_more" => JSON::Any.new(false)})
        end

        # `limit` 校验与取值分离，避免 `read` 圈复杂度继续膨胀（ameba 上限 12）。
        private def self.limit_error(params : Hash(String, JSON::Any)) : String?
          raw = params["limit"]?
          return unless raw
          parsed = raw.raw.as?(Int64)
          return if parsed && parsed >= 1 && parsed <= 1000
          "limit must be an integer between 1 and 1000"
        end

        private def self.limit_of(params : Hash(String, JSON::Any)) : Int32
          raw = params["limit"]?
          parsed = raw ? raw.raw.as?(Int64) : nil
          parsed ? parsed.to_i : 0
        end

        private def self.entry_json(row : ::Sebas::Platform::Store::SessionQueryRow,
                                    latest : ::Sebas::Platform::Store::TranscriptRow?) : Hash(String, JSON::Any)
          archived = row.archived_path
          fork_id = row.fork_id
          {
            "session_key"    => JSON::Any.new(row.session_key),
            "agent_id"       => JSON::Any.new(row.agent_id),
            "kind"           => JSON::Any.new(row.kind),
            "status"         => JSON::Any.new(row.status),
            "last_active_at" => JSON::Any.new(row.last_active_at),
            "archived_path"  => archived ? JSON::Any.new(archived) : JSON::Any.new(nil),
            # fork_child 会话带 fork_id；其余 kind 与「只有转录的隐式行」显式 null
            # （契约 §4.3：区分「没有」与「未暴露」）。
            "fork_id"      => fork_id ? JSON::Any.new(fork_id) : JSON::Any.new(nil),
            "source"       => source_json(row, latest),
            "last_message" => last_message_json(latest),
          }
        end

        # sessions.list 的 source 投影（M11-WP3 #929，契约 external-conversation-session-model.md
        # §4.5）：非外部会话为 null；外部会话从五段键取三元组，conversation_type
        # 顺序为「会话行持久化值 → peer 形态分类器 → unknown」；title 待 WP4 名称
        # 缓存，account_name 暂无账号 display_name 配置时回退 account_id。
        private def self.source_json(row : ::Sebas::Platform::Store::SessionQueryRow,
                                     latest : ::Sebas::Platform::Store::TranscriptRow?) : JSON::Any
          parts = ::Sebas::Platform::Store::SessionKey.source_parts(row.session_key)
          return JSON::Any.new(nil) unless parts && row.kind == "user"
          conversation_type = row.conversation_type
          conversation_type = if conversation_type.nil? || conversation_type.empty?
                                ::Sebas::Platform::Bus::ConversationTarget.classify(
                                  parts[:channel_type], parts[:conversation_id])
                              else
                                ::Sebas::Platform::Bus::ConversationTarget.normalize_conversation_type(
                                  conversation_type)
                              end
          thread_id = latest.try(&.source).try(&.thread_id)
          JSON::Any.new({
            "channel_type"      => JSON::Any.new(parts[:channel_type]),
            "account_id"        => JSON::Any.new(parts[:account_id]),
            "account_name"      => JSON::Any.new(parts[:account_id]),
            "conversation_type" => JSON::Any.new(conversation_type),
            "conversation_id"   => JSON::Any.new(parts[:conversation_id]),
            "thread_id"         => thread_id ? JSON::Any.new(thread_id) : JSON::Any.new(nil),
            "title"             => JSON::Any.new(nil),
          })
        end

        # last_message 投影：最近一条转录行的截断预览（≤120 字符）、发送者与时刻；
        # 无转录行为 null。
        private def self.last_message_json(latest : ::Sebas::Platform::Store::TranscriptRow?) : JSON::Any
          return JSON::Any.new(nil) unless latest
          preview = latest.content.size > 120 ? latest.content[0, 120] : latest.content
          sender_id = latest.source.try(&.sender_id)
          JSON::Any.new({
            "preview"   => JSON::Any.new(preview),
            "sender_id" => sender_id ? JSON::Any.new(sender_id) : JSON::Any.new(nil),
            "at"        => JSON::Any.new(latest.created_at),
          })
        end

        # sessions.read 行带来源时的 sender 投影；display_name 待 WP4 名称缓存，当前 null。
        private def self.sender_json(source : ::Sebas::Platform::Bus::MessageSource) : Hash(String, JSON::Any)
          {
            "id"           => JSON::Any.new(source.sender_id),
            "display_name" => JSON::Any.new(nil),
          }
        end

        private def self.resolve_statuses(filter : ::Sebas::Admin::IPC::SessionFilter?) : Array(String)?
          return DEFAULT_STATUSES unless filter
          return filter.includes if filter.includes
          # 显式 `*` = 不限（含 archived）
          return if filter.excludes.empty?
          DEFAULT_STATUSES.reject { |status| filter.excludes.includes?(status) }
        end
      end
    end
  end
end
