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
      # fork_id：kind='fork_child' 的会话所属 fork（其余 kind 恒 nil）——管理面
      # 由 sessions.list 的 entries 暴露，供运行/分叉视图对齐 fork 谱系。
      # sealed_segment_count / last_sealed_at（M12.8-WP2 #1161）：从
      # session_topic_segments 按 session_key 聚合 status='sealed' 的段数与最近
      # sealed_at；无 sealed 段为 0 / nil（区分「没有」与「未暴露」）。所有构造
      # 路径（含隐式 active 行）均保留默认值，不丢列。
      record SessionQueryRow, session_key : String, agent_id : String, kind : String,
        status : String, last_active_at : String, archived_path : String?,
        fork_id : String? = nil, conversation_type : String? = nil,
        sealed_segment_count : Int64 = 0, last_sealed_at : String? = nil

      # 回填结果（#429 sessions.list 迁移）：插入行数与无法解析会话键的条数。
      record SessionBackfill, inserted : Int64, unparsable : Int64

      # 五段会话键 `agent:<agent_id>:<account_id>:<channel_type>:<peer>` 的解析。
      # 写路径（lifecycle#touch 调用方）本就显式给 agent_id/kind；这里只服务
      # 两类「只有键、没有元数据」的读者：迁移回填与 transcripts 隐式补入行。
      module SessionKey
        # 无法解析出 agent_id 的历史键统一占位（#429 契约：宁留占位不丢键）
        UNKNOWN_AGENT_ID = "unknown"
        # 非外部会话的账号段 / 渠道段（M11-WP3 #929）：管理面 source 投影为 null。
        INTERNAL_ACCOUNTS = {"internal", "hooks"}
        INTERNAL_CHANNELS = {"subagent", "fork", "collaboration", "notice"}

        def self.agent_id(key : String) : String?
          parts = split(key)
          return unless parts
          parts[1].empty? ? nil : parts[1]
        end

        # channel 段 → sessions.kind：subagent / collaboration / notice 同名；fork → fork_child
        # （与 migration 10、Fork::Executor 既有口径一致，TUI 也按 fork_child 查）；
        # 其余渠道一律 user。
        def self.kind_for(key : String) : String
          parts = split(key)
          return "user" unless parts
          case parts[3]
          when "subagent"      then "subagent"
          when "collaboration" then "collaboration"
          when "notice"        then "notice"
          when "fork"          then "fork_child"
          else                      "user"
          end
        end

        # 来源三元组（外部会话才返回）：channel_type / account_id / conversation_id。
        # 与 MessageSource.from_session_key 同口径：非五段键、内部账号（internal /
        # hooks）、内部渠道（subagent / fork / collaboration / notice）或空段返回 nil。
        # 管理面 sessions.list 的 source 投影与它共用这一处解析。
        def self.source_parts(key : String) : NamedTuple(channel_type: String, account_id: String, conversation_id: String)?
          parts = split(key)
          return unless parts
          return if INTERNAL_ACCOUNTS.includes?(parts[2]) || INTERNAL_CHANNELS.includes?(parts[3])
          return if parts[2].empty? || parts[3].empty? || parts[4].empty?
          {channel_type: parts[3], account_id: parts[2], conversation_id: parts[4]}
        end

        # 严格五段：多一段或少一段都算不可解析（peer 可能含 `/`，但不允许 `:`）
        private def self.split(key : String) : Array(String)?
          parts = key.split(":", 5)
          return unless parts.size == 5
          return unless parts[0] == "agent"
          parts
        end
      end

      # Store include 本 module 获得会话列表查询（include 行在 store.cr class Store 内）。
      module SessionQueryStoreMethods
        # 聚合子查询按 session_key 取 sealed 段数与最近 sealed_at：复用既有
        # idx_session_topic_segments_session_seq 的 session_key 前缀（INDEXED BY 钉住
        # 该既有索引，避免 SQLite 在多个同前缀索引间漂移）；无 sealed 段时 COUNT=0、
        # MAX=NULL。首版不加 MAX(sealed_at) 覆盖索引（契约 §7 先观察）。
        private def sealed_segment_projection(outer : String) : String
          "(SELECT COUNT(*) FROM session_topic_segments seg INDEXED BY idx_session_topic_segments_session_seq " \
          "WHERE seg.session_key = #{outer}.session_key AND seg.status = 'sealed') AS sealed_segment_count, " \
          "(SELECT MAX(seg.sealed_at) FROM session_topic_segments seg INDEXED BY idx_session_topic_segments_session_seq " \
          "WHERE seg.session_key = #{outer}.session_key AND seg.status = 'sealed') AS last_sealed_at"
        end

        private def session_query_projection(outer : String) : String
          "#{outer}.session_key, #{outer}.agent_id, #{outer}.kind, #{outer}.status, " \
          "#{outer}.last_active_at, #{outer}.archived_path, #{outer}.fork_id, " \
          "#{outer}.conversation_type, #{sealed_segment_projection(outer)}"
        end

        # statuses / kinds / agent_ids 为 nil 表示不限；excluded_* 为排除集（`!value` 语义）。
        # 返回按 last_active_at 倒序的合并结果（sessions 表行优先于隐式补入行）。
        def session_query_rows(statuses : Array(String)? = nil,
                               excluded_statuses : Array(String)? = nil,
                               kinds : Array(String)? = nil,
                               excluded_kinds : Array(String)? = nil,
                               agent_ids : Array(String)? = nil,
                               excluded_agent_ids : Array(String)? = nil) : Array(SessionQueryRow)
          rows = session_rows_matching(statuses, excluded_statuses, kinds, excluded_kinds,
            agent_ids, excluded_agent_ids)
          rows.concat(transcript_only_rows(statuses, excluded_statuses, kinds, excluded_kinds,
            agent_ids, excluded_agent_ids))
          rows.sort! { |a, b| b.last_active_at <=> a.last_active_at }
          rows
        end

        # transcripts → sessions 回填（#429 迁移 v14 的设计增补）：
        # 只补「有转录、无 sessions 行」的键，幂等；agent_id 取键第二段，channel 段
        # 映射 kind；解析不了的键落 unknown 占位并计数（不静默丢键）。
        # created_at 取该键最早转录时间、last_active_at 取最晚——与
        # lifecycle#touch 的 created/last 语义对齐，排序不错位。
        def backfill_session_rows : SessionBackfill
          candidates = [] of Tuple(String, String, String, String, String)
          unparsable = 0_i64
          existing = Set(String).new
          @db.query("SELECT session_key FROM sessions") do |result_set|
            result_set.each { existing << result_set.read(String) }
          end
          @db.query("SELECT session_key, MIN(created_at), MAX(created_at) FROM transcripts GROUP BY session_key") do |result_set|
            result_set.each do
              key = result_set.read(String)
              next if existing.includes?(key)
              created_at = result_set.read(String)
              last_active_at = result_set.read(String)
              agent_id = SessionKey.agent_id(key)
              unparsable += 1 if agent_id.nil?
              candidates << {key, agent_id || SessionKey::UNKNOWN_AGENT_ID, SessionKey.kind_for(key), created_at, last_active_at}
            end
          end
          inserted = 0_i64
          return SessionBackfill.new(inserted, unparsable) if candidates.empty?
          @db.transaction do |tx|
            candidates.each do |(key, agent_id, kind, created_at, last_active_at)|
              inserted += tx.connection.exec(
                "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) VALUES (?, ?, ?, NULL, 'active', ?, ?) ON CONFLICT(session_key) DO NOTHING",
                key, agent_id, kind, last_active_at, created_at
              ).rows_affected
            end
          end
          SessionBackfill.new(inserted, unparsable)
        end

        # 单会话元数据读取（sessions.read 判定归档路径用；无 sessions 行返回 nil）
        def session_query_row(session_key : String) : SessionQueryRow?
          @db.query_one?(
            "SELECT #{session_query_projection("sessions")} FROM sessions WHERE session_key = ?",
            session_key) do |result_set|
            read_session_query_row(result_set)
          end
        end

        private def session_rows_matching(statuses : Array(String)?,
                                          excluded_statuses : Array(String)?,
                                          kinds : Array(String)?,
                                          excluded_kinds : Array(String)?,
                                          agent_ids : Array(String)? = nil,
                                          excluded_agent_ids : Array(String)? = nil) : Array(SessionQueryRow)
          clauses = [] of String
          params = [] of ::DB::Any
          append_in_filter(clauses, params, "status", statuses)
          append_not_in_filter(clauses, params, "status", excluded_statuses)
          append_in_filter(clauses, params, "kind", kinds)
          append_not_in_filter(clauses, params, "kind", excluded_kinds)
          append_in_filter(clauses, params, "agent_id", agent_ids)
          append_not_in_filter(clauses, params, "agent_id", excluded_agent_ids)
          sql = "SELECT #{session_query_projection("sessions")} FROM sessions"
          sql += " WHERE #{clauses.join(" AND ")}" unless clauses.empty?
          rows = [] of SessionQueryRow
          @db.query(sql, args: params) do |result_set|
            result_set.each { rows << read_session_query_row(result_set) }
          end
          rows
        end

        # 隐式补入：只有转录、没有 sessions 行的会话键（旧版 sessions.list 的全集），
        # 按 agent_id/kind/status 从键推导后再用同一组过滤条件在内存里筛选。
        private def transcript_only_rows(statuses : Array(String)?,
                                         excluded_statuses : Array(String)?,
                                         kinds : Array(String)?,
                                         excluded_kinds : Array(String)?,
                                         agent_ids : Array(String)? = nil,
                                         excluded_agent_ids : Array(String)? = nil) : Array(SessionQueryRow)
          return [] of SessionQueryRow unless implicit_included?(statuses, excluded_statuses, "active")
          rows = [] of SessionQueryRow
          @db.query(
            "SELECT t.session_key, MAX(t.created_at) AS last_active_at, " \
            "#{sealed_segment_projection("t")} FROM transcripts t " \
            "WHERE t.session_key NOT IN (SELECT session_key FROM sessions) " \
            "GROUP BY t.session_key") do |result_set|
            result_set.each do
              key = result_set.read(String)
              last_active_at = result_set.read(String)
              sealed_segment_count = result_set.read(Int64)
              last_sealed_at = result_set.read(String?)
              agent_id = SessionKey.agent_id(key) || SessionKey::UNKNOWN_AGENT_ID
              kind = SessionKey.kind_for(key)
              next unless implicit_included?(kinds, excluded_kinds, kind)
              next unless implicit_included?(agent_ids, excluded_agent_ids, agent_id)
              # 只有转录、没有 sessions 行的历史会话：无对话目标事实，投影 unknown
              # （Q2=A：不推断、不回填）；封口字段按 session_key 聚合（无段为 0/null）。
              rows << SessionQueryRow.new(key, agent_id, kind, "active", last_active_at, nil,
                nil, "unknown", sealed_segment_count, last_sealed_at)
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
            result_set.read(String), result_set.read(String), result_set.read(String?),
            result_set.read(String?), result_set.read(String?),
            sealed_segment_count: result_set.read(Int64),
            last_sealed_at: result_set.read(String?)
          )
        end

        # 每个会话最近一条转录行（sessions.list 的 last_message 投影用；一次查询
        # 取回全部会话，避免逐行 N+1）。无转录的会话不在结果中。
        def latest_transcripts : Hash(String, TranscriptRow)
          rows = {} of String => TranscriptRow
          @db.query(
            "SELECT t.id, t.session_key, t.role, t.content, t.created_at, t.source " \
            "FROM transcripts t JOIN (" \
            "  SELECT session_key, MAX(id) AS id FROM transcripts GROUP BY session_key" \
            ") latest ON t.id = latest.id"
          ) do |result_set|
            result_set.each do
              transcript = read_transcript(result_set)
              rows[transcript.session_key] = transcript
            end
          end
          rows
        end
      end
    end
  end
end
