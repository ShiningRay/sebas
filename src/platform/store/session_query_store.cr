# frozen_string_literal: true

# 会话列表查询（M6.7-WP2，契约 fork-join-lifecycle.md §4.2）：
# sessions.list 的事实来源由 transcripts 去重键改为 sessions 表——status/kind
# 只存在于会话元数据表，转录去重键无法表达这两个维度。
#
# 为不丢失「只有转录、从未 touch 过 sessions 行」的历史会话（旧版 sessions.list
# 正是只读这些键），查询把这类键按 active/user 隐式并入——与 lifecycle#touch
# 的缺省写入值同口径，故默认过滤（status=active+dormant、kind 不限）行为一致。
#
# 跨表排序用内存合并而非 UNION 子查询：会话量受运行实例规模约束，内存合并
# 比「UNION ALL + 外层 WHERE」更易读，且避免两个来源的时间戳精度差被 SQL
# 比较语义放大（sessions 用纳秒精度、transcripts 用秒级，均为 RFC3339 前缀一致）。
module Sebas
  module Platform
    module Store
      # 列表项（不含 created_at：管理面列表只需排序键与身份维度）
      record SessionQueryRow, session_key : String, agent_id : String, kind : String,
        status : String, last_active_at : String, archived_path : String?

      # Store include 本 module 获得会话列表查询（include 行在 store.cr class Store 内）。
      module SessionQueryStoreMethods
        SESSION_QUERY_COLUMNS = "session_key, agent_id, kind, status, last_active_at, archived_path"

        # statuses / kinds 为 nil 表示不限；excluded_* 为排除集（`!value` 语义）。
        # 返回按 last_active_at 倒序的合并结果（sessions 表行优先于隐式补入行）。
        def session_query_rows(statuses : Array(String)? = nil,
                               excluded_statuses : Array(String)? = nil,
                               kinds : Array(String)? = nil,
                               excluded_kinds : Array(String)? = nil) : Array(SessionQueryRow)
          rows = session_rows_matching(statuses, excluded_statuses, kinds, excluded_kinds)
          rows.concat(transcript_only_rows(statuses, excluded_statuses, kinds, excluded_kinds))
          rows.sort! { |a, b| b.last_active_at <=> a.last_active_at }
          rows
        end

        # 单会话元数据读取（sessions.read 判定归档路径用；无 sessions 行返回 nil）
        def session_query_row(session_key : String) : SessionQueryRow?
          @db.query_one?(
            "SELECT #{SESSION_QUERY_COLUMNS} FROM sessions WHERE session_key = ?",
            session_key) do |result_set|
            read_session_query_row(result_set)
          end
        end

        private def session_rows_matching(statuses : Array(String)?,
                                          excluded_statuses : Array(String)?,
                                          kinds : Array(String)?,
                                          excluded_kinds : Array(String)?) : Array(SessionQueryRow)
          clauses = [] of String
          params = [] of ::DB::Any
          append_in_filter(clauses, params, "status", statuses)
          append_not_in_filter(clauses, params, "status", excluded_statuses)
          append_in_filter(clauses, params, "kind", kinds)
          append_not_in_filter(clauses, params, "kind", excluded_kinds)
          sql = "SELECT #{SESSION_QUERY_COLUMNS} FROM sessions"
          sql += " WHERE #{clauses.join(" AND ")}" unless clauses.empty?
          rows = [] of SessionQueryRow
          @db.query(sql, args: params) do |result_set|
            result_set.each { rows << read_session_query_row(result_set) }
          end
          rows
        end

        # 隐式补入：只有转录、没有 sessions 行的会话键（旧版 sessions.list 的全集），
        # 按 active/user 归类后再用同一组过滤条件在内存里筛选。
        private def transcript_only_rows(statuses : Array(String)?,
                                         excluded_statuses : Array(String)?,
                                         kinds : Array(String)?,
                                         excluded_kinds : Array(String)?) : Array(SessionQueryRow)
          return [] of SessionQueryRow unless implicit_included?(statuses, excluded_statuses, "active")
          return [] of SessionQueryRow unless implicit_included?(kinds, excluded_kinds, "user")
          rows = [] of SessionQueryRow
          @db.query(
            "SELECT session_key, MAX(created_at) AS last_active_at FROM transcripts " \
            "WHERE session_key NOT IN (SELECT session_key FROM sessions) " \
            "GROUP BY session_key") do |result_set|
            result_set.each do
              rows << SessionQueryRow.new(
                result_set.read(String), "", "user", "active",
                result_set.read(String), nil
              )
            end
          end
          rows
        end

        # 隐式值与过滤条件是否相容（include 为 nil = 不限；excluded 命中即排除）
        private def implicit_included?(includes : Array(String)?, excludes : Array(String)?,
                                       value : String) : Bool
          return false if includes && !includes.includes?(value)
          return false if excludes && excludes.includes?(value)
          true
        end

        private def append_in_filter(clauses : Array(String), params : Array(::DB::Any),
                                     column : String, values : Array(String)?) : Nil
          return if values.nil? || values.empty?
          placeholders = values.map { "?" }.join(", ")
          clauses << "#{column} IN (#{placeholders})"
          values.each { |value| params << value }
        end

        private def append_not_in_filter(clauses : Array(String), params : Array(::DB::Any),
                                         column : String, values : Array(String)?) : Nil
          return if values.nil? || values.empty?
          placeholders = values.map { "?" }.join(", ")
          clauses << "#{column} NOT IN (#{placeholders})"
          values.each { |value| params << value }
        end

        private def read_session_query_row(result_set) : SessionQueryRow
          SessionQueryRow.new(
            result_set.read(String), result_set.read(String), result_set.read(String),
            result_set.read(String), result_set.read(String), result_set.read(String?)
          )
        end
      end
    end
  end
end
