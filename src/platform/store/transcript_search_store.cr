# frozen_string_literal: true

require "json"
require "../../log"
require "./search_text"
require "./session_query_store"

# 会话全文检索的存储层原语（M11.5-WP1 #971，契约 transcript-full-text-search.md §4.1/§4.3/§4.4）：
#
# - 写入：`index_transcripts` 把一批转写行（只取 role ∈ {user, agent}）按
#   `kind='session'`、`key='<session_key>:<transcript_id>'`、`body=SearchText.normalize_body`
#   写入 `search` 虚表，并在同一事务内推进 memo `transcript_search_cursor`；
#   只 INSERT、不逐行 DELETE（`key` 是 UNINDEXED 列，按 key 删除是整表扫描）。
# - 读取：`search_transcripts` 固定 `search MATCH ? AND kind = 'session'` 加
#   `substr(key, 1, ?) = ?` 范围过滤（不用 `LIKE`，会话键含 `_` 与 `%` 会被通配放宽），
#   取数后按 `transcripts` 真值校验（行存在、键声明的会话键与行一致、命中范围一致），
#   不符即丢弃并 `Log.warn`；权限判定只取决于这一步校验，不取决于 SQL 过滤。
# - 游标：memo `transcript_search_cursor` 记 `{"v": <索引格式版本>, "id": <已索引的最大
#   transcripts.id>}`；版本常量 `TRANSCRIPT_SEARCH_FORMAT_VERSION` 供 WP2 #972 判断
#   是否需要清空 `kind='session'` 行后从 0 重建。
module Sebas
  module Platform
    module Store
      # 索引格式版本（契约 §4.3）：规范化规则或键格式变更时递增；memo 的 v 与它不等
      # 即清空 kind='session' 行、游标归零后重建。
      TRANSCRIPT_SEARCH_FORMAT_VERSION = 1

      # 游标 memo 键（契约 §4.3）。
      TRANSCRIPT_SEARCH_CURSOR_MEMO = "transcript_search_cursor"

      # 入索引的转写角色闭集（契约 §4.1：模型回复在库里的 role 是 agent）。
      TRANSCRIPT_SEARCH_ROLES = {"user", "agent"}

      # 游标 memo 的解析结果。version=0 表示 memo 缺失/损坏（WP2 据此走重建路径）。
      record TranscriptSearchCursor, version : Int32, id : Int64

      # 单批索引结果（M11.5-WP2 #972）：indexed 为写入的索引行数，rows 为本批读到的
      # 转写行数（含被角色过滤跳过的行），cursor 为本批提交后的游标，truncated 表示
      # 因事务预算超时在当前行截断本批。
      record TranscriptIndexBatch, indexed : Int32, rows : Int32, cursor : Int64, truncated : Bool

      module TranscriptSearchStoreMethods
        # 事务化批量写：rows 为按 id 升序读取的一批 transcripts 行，cursor_id 为本批
        # 处理到的最大 transcripts.id（可含被角色过滤跳过的行）。同一事务内写索引行
        # 与游标；任一步失败整批回滚、游标不动。返回实际提交的游标 id（不小于本批
        # 行里的最大 id，避免调用方传小游标导致重复索引）。
        def index_transcripts(rows : Array(TranscriptRow), cursor_id : Int64,
                              version : Int32 = TRANSCRIPT_SEARCH_FORMAT_VERSION) : Int64
          max_row_id = rows.empty? ? 0_i64 : rows.max_of(&.id)
          final_cursor = Math.max(cursor_id, max_row_id)
          @db.transaction do |tx|
            conn = tx.connection
            rows.each do |row|
              next unless TRANSCRIPT_SEARCH_ROLES.includes?(row.role)
              conn.exec(
                "INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
                transcript_search_key(row.session_key, row.id),
                SearchText.normalize_body(row.content)
              )
            end
            write_transcript_search_cursor(conn, version, final_cursor)
          end
          final_cursor
        end

        # 单批索引（M11.5-WP2 #972，契约 §4.3）：同一事务内读 `id > after_id` 的至多
        # limit 行（ORDER BY id）→ 按角色闭集过滤 → 规范化 → 写索引行 → 写游标。
        # 事务预算超时在当前行截断本批（至少处理一行保证游标前进）；任一步失败整批
        # 回滚、游标不动。
        def index_transcripts_batch(after_id : Int64, limit : Int32 = 500,
                                    budget : ::Time::Span = 50.milliseconds,
                                    version : Int32 = TRANSCRIPT_SEARCH_FORMAT_VERSION) : TranscriptIndexBatch
          return TranscriptIndexBatch.new(0, 0, after_id, false) if limit <= 0
          indexed = 0
          consumed = 0
          final_cursor = after_id
          truncated = false
          @db.transaction do |tx|
            conn = tx.connection
            started = ::Time.instant
            rows = [] of TranscriptRow
            conn.query(
              "SELECT id, session_key, role, content, created_at, source FROM transcripts " \
              "WHERE id > ? ORDER BY id LIMIT ?",
              after_id, limit
            ) do |result_set|
              result_set.each { rows << read_transcript(result_set) }
            end
            rows.each_with_index do |row, index|
              if index > 0 && (::Time.instant - started) >= budget
                truncated = true
                break
              end
              if TRANSCRIPT_SEARCH_ROLES.includes?(row.role)
                conn.exec(
                  "INSERT INTO search (kind, key, body) VALUES ('session', ?, ?)",
                  transcript_search_key(row.session_key, row.id),
                  SearchText.normalize_body(row.content)
                )
                indexed += 1
              end
              final_cursor = row.id
              consumed += 1
            end
            write_transcript_search_cursor(conn, version, final_cursor)
          end
          TranscriptIndexBatch.new(indexed, consumed, final_cursor, truncated)
        end

        # 会话检索（契约 §4.4）：match 是 SearchText.to_match 规范化后的 MATCH 串；
        # session_key 精确范围、agent_id 按会话键第二段范围，二者皆 nil 为全局，同时
        # 给出取交集。空 MATCH 串直接返回空结果、不查库。
        def search_transcripts(match : String, session_key : String? = nil, agent_id : String? = nil,
                               limit : Int32 = 20, offset : Int32 = 0) : Array(TranscriptRow)
          return [] of TranscriptRow if match.strip.empty?
          return [] of TranscriptRow if limit <= 0 || offset < 0
          if (scope_key = session_key) && (scope_agent = agent_id)
            return [] of TranscriptRow unless SessionKey.agent_id(scope_key) == scope_agent
          end

          prefix = transcript_search_scope_prefix(session_key, agent_id)
          sql = "SELECT key, rank FROM search WHERE search MATCH ? AND kind = 'session'"
          args = [] of ::DB::Any
          args << match
          if prefix
            sql += " AND substr(key, 1, ?) = ?"
            args << prefix.size
            args << prefix
          end
          # 同分先按 FTS rowid 倒序（正常写入路径与 transcripts.id 同序），取回后再按
          # transcripts.id 精确排序，保证分页稳定。
          sql += " ORDER BY rank, rowid DESC LIMIT ? OFFSET ?"
          args << limit
          args << offset

          candidates = [] of {String, Float64}
          begin
            @db.query(sql, args: args) do |result_set|
              result_set.each do
                candidates << {result_set.read(String), result_set.read(Float64)}
              end
            end
          rescue ex : ::DB::Error | ::SQLite3::Exception
            Sebas::Log.warn { "fts transcript query rejected: #{ex.message}" }
            return [] of TranscriptRow
          end

          hits = [] of {TranscriptRow, Float64}
          candidates.each do |(key, rank)|
            transcript = validate_transcript_search_key(key, session_key, agent_id)
            hits << {transcript, rank} if transcript
          end
          # 按 rank 升序（FTS5 越小越相关），同分按 transcripts.id 倒序（契约 §4.4）。
          hits.sort! do |a, b|
            rank_cmp = a[1] <=> b[1]
            rank_cmp == 0 ? b[0].id <=> a[0].id : rank_cmp
          end
          hits.map { |(transcript, _)| transcript }
        end

        # 读取游标 memo。缺失或内容损坏返回 version=0/id=0（WP2 视作格式版本不等，
        # 清空会话索引后从 0 重建）；损坏时留 WARN。
        def transcript_search_cursor : TranscriptSearchCursor
          raw = memo_get(TRANSCRIPT_SEARCH_CURSOR_MEMO)
          return TranscriptSearchCursor.new(0, 0_i64) unless raw
          parsed = JSON.parse(raw)
          version = parsed["v"]?.try(&.as_i?)
          id = parsed["id"]?.try(&.as_i64?)
          if version && id && id >= 0
            TranscriptSearchCursor.new(version, id)
          else
            Sebas::Log.warn { "transcript search cursor malformed; treating as empty" }
            TranscriptSearchCursor.new(0, 0_i64)
          end
        rescue ex : ::JSON::ParseException | ::TypeCastError
          Sebas::Log.warn(exception: ex) { "transcript search cursor unreadable; treating as empty" }
          TranscriptSearchCursor.new(0, 0_i64)
        end

        # 写入游标 memo（默认当前格式版本）。重建时用 id=0 归零。
        def set_transcript_search_cursor(id : Int64, version : Int32 = TRANSCRIPT_SEARCH_FORMAT_VERSION) : Nil
          memo_replace(TRANSCRIPT_SEARCH_CURSOR_MEMO, {v: version, id: id}.to_json)
        end

        # 清空会话索引行（格式版本切换重建用；memory / note 行不动）。
        def clear_transcript_search_index : Nil
          @db.exec("DELETE FROM search WHERE kind = 'session'")
        end

        # 格式版本切换重建：清空会话索引行并把游标归零到当前版本（同一事务，
        # M11.5-WP2 #972 契约 §4.3）。
        def reset_transcript_search_index(version : Int32 = TRANSCRIPT_SEARCH_FORMAT_VERSION) : Nil
          @db.transaction do |tx|
            conn = tx.connection
            conn.exec("DELETE FROM search WHERE kind = 'session'")
            write_transcript_search_cursor(conn, version, 0_i64)
          end
        end

        # 会话 GC 同事务清索引（M11.5-WP2 #972 契约 §4.5）：只删该会话的
        # kind='session' 行，用 substr 等值前缀（会话键含 `_` / `%`，不用 LIKE）。
        # 由 Lifecycle::Store#gc_archived 在删除 transcripts 的同一事务连接上调用。
        def delete_transcript_search_for_session(conn : ::DB::Connection, session_key : String) : Nil
          prefix = "#{session_key}:"
          conn.exec(
            "DELETE FROM search WHERE kind = 'session' AND substr(key, 1, ?) = ?",
            prefix.size, prefix
          )
        end

        # 会话索引键（契约 §4.1）：`<session_key>:<transcript_id>`，解析按最右一个冒号。
        def transcript_search_key(session_key : String, transcript_id : Int64) : String
          "#{session_key}:#{transcript_id}"
        end

        private def write_transcript_search_cursor(conn : ::DB::Connection, version : Int32, id : Int64) : Nil
          conn.exec(
            "INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?) " \
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            TRANSCRIPT_SEARCH_CURSOR_MEMO, {v: version, id: id}.to_json, ::Time.utc.to_rfc3339
          )
        end

        # 范围过滤的键前缀：精确会话范围 `<session_key>:`；agent 范围
        # `agent:<agent_id>:`（五段会话键的第二段）；全局返回 nil。
        private def transcript_search_scope_prefix(session_key : String?, agent_id : String?) : String?
          if session_key
            "#{session_key}:"
          elsif agent_id
            "agent:#{agent_id}:"
          end
        end

        # 真值校验（契约 §4.4 / E11）：按最右一个冒号解析 transcript_id，回 transcripts
        # 表取行；行不存在、键声明的会话键与行不一致、或不在请求范围内，丢弃并 WARN。
        private def validate_transcript_search_key(key : String, session_key : String?,
                                                   agent_id : String?) : TranscriptRow?
          colon = key.rindex(':')
          unless colon
            Sebas::Log.warn { "transcript index row rejected: malformed key" }
            return
          end
          claimed_session_key = key[0, colon]
          transcript_id = key[(colon + 1)..].to_i64?
          unless transcript_id
            Sebas::Log.warn { "transcript index row rejected: malformed transcript id" }
            return
          end
          transcript = transcript_row_by_id(transcript_id)
          unless transcript
            Sebas::Log.warn { "transcript index row rejected: transcript #{transcript_id} missing" }
            return
          end
          if transcript.session_key != claimed_session_key
            Sebas::Log.warn { "transcript index row rejected: transcript #{transcript_id} session mismatch" }
            return
          end
          if (scope_key = session_key) && transcript.session_key != scope_key
            Sebas::Log.warn { "transcript index row rejected: transcript #{transcript_id} outside session scope" }
            return
          end
          if (scope_agent = agent_id) && SessionKey.agent_id(transcript.session_key) != scope_agent
            Sebas::Log.warn { "transcript index row rejected: transcript #{transcript_id} outside agent scope" }
            return
          end
          transcript
        end

        private def transcript_row_by_id(id : Int64) : TranscriptRow?
          @db.query_one?(
            "SELECT id, session_key, role, content, created_at, source FROM transcripts WHERE id = ?",
            id
          ) do |result_set|
            read_transcript(result_set)
          end
        end
      end
    end
  end
end
