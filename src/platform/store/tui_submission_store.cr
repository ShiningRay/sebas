# frozen_string_literal: true

# TUI 入站提交持久化（M6.5-WP4 #267）：`tui.input` 的幂等三件套落点。
#
# 契约（docs/design/proposals/tui-conversational-console.md §3.1）：
# - 主键 event_id = `tui:<peer>:<client_submission_id>`，由服务端派生后回显；
# - (peer, client_submission_id) 唯一：同一键重发不二次入 bus，只回放既有终态；
# - 同一键不同正文拒绝（client_submission_conflict），不覆盖已冻结的 content；
# - 状态机 pending → admitted | duplicate | rejected | handled，另有
#   recovery_required（记录损坏或无法安全重放时的原子终态）。handled 表示命中
#   对话层命令并已在 admission 前短路（M8.6-WP1 #653）：不进批次、无 turn。
#
# 与 session_inputs 的分工：session_inputs 是调度面的去重事实源（event_id 唯一
# 约束），本表是「客户端提交」的可查询视图——ok_response 丢失后客户端按
# client_submission_id 找回，崩溃重启后按 status=pending 重放。
module Sebas
  module Platform
    module Store
      # 提交状态（契约 §3.1 状态机）
      TUI_SUBMISSION_STATUSES = %w[pending admitted duplicate rejected handled recovery_required]

      # 列顺序与 TUI_SUBMISSION_COLUMNS 一致，读取处按同序构造
      alias TuiSubmissionRow = {String, String, String, String, String, String, String?, String, String}

      record TuiSubmission,
        event_id : String,
        peer : String,
        client_submission_id : String,
        session_key : String,
        content : String,
        status : String,
        reason : String?,
        created_at : String,
        updated_at : String

      module TuiSubmissionStoreMethods
        TUI_SUBMISSION_COLUMNS =
          "event_id, peer, client_submission_id, session_key, content, status, reason, created_at, updated_at"

        # 幂等创建：只插入新行（同键已存在则不动，返回 false）。
        # 返回 true = 本次真正创建，调用方据此决定是否入 bus。
        def create_tui_submission(peer : String, client_submission_id : String,
                                  session_key : String, content : String,
                                  event_id : String) : Bool
          now = ::Time.utc.to_rfc3339(fraction_digits: 9)
          result = @db.exec(
            "INSERT INTO tui_submissions " \
            "(event_id, peer, client_submission_id, session_key, content, status, created_at, updated_at) " \
            "VALUES (?, ?, ?, ?, ?, 'pending', ?, ?) ON CONFLICT DO NOTHING",
            event_id, peer, client_submission_id, session_key, content, now, now
          )
          result.rows_affected.positive?
        end

        def tui_submission(event_id : String) : TuiSubmission?
          @db.query_one?(
            "SELECT #{TUI_SUBMISSION_COLUMNS} FROM tui_submissions WHERE event_id = ?",
            event_id
          ) do |result_set|
            tui_submission_from(result_set)
          end
        end

        def tui_submission(peer : String, client_submission_id : String) : TuiSubmission?
          @db.query_one?(
            "SELECT #{TUI_SUBMISSION_COLUMNS} FROM tui_submissions " \
            "WHERE peer = ? AND client_submission_id = ?",
            peer, client_submission_id
          ) do |result_set|
            tui_submission_from(result_set)
          end
        end

        # 重放扫描：只取 pending，按创建顺序（同毫秒用 event_id 兜底稳定序）。
        def pending_tui_submissions : Array(TuiSubmission)
          rows = [] of TuiSubmission
          @db.query(
            "SELECT #{TUI_SUBMISSION_COLUMNS} FROM tui_submissions WHERE status = 'pending' " \
            "ORDER BY created_at, event_id"
          ) do |result_set|
            result_set.each { rows << tui_submission_from(result_set) }
          end
          rows
        end

        # 状态迁移：只从 pending 出发（终态不再改写，保证 admission 与状态迁移
        # 的单调性）；返回是否真的迁移了。
        def transition_tui_submission(event_id : String, status : String, reason : String? = nil) : Bool
          raise StoreError.new("unknown tui submission status #{status}") unless TUI_SUBMISSION_STATUSES.includes?(status)
          now = ::Time.utc.to_rfc3339(fraction_digits: 9)
          result = @db.exec(
            "UPDATE tui_submissions SET status = ?, reason = COALESCE(?, reason), updated_at = ? " \
            "WHERE event_id = ? AND status = 'pending'",
            status, reason, now, event_id
          )
          result.rows_affected.positive?
        end

        private def tui_submission_from(result_set : ::DB::ResultSet) : TuiSubmission
          TuiSubmission.new(
            result_set.read(String), result_set.read(String), result_set.read(String),
            result_set.read(String), result_set.read(String), result_set.read(String),
            result_set.read(String?), result_set.read(String), result_set.read(String)
          )
        end
      end
    end
  end
end
