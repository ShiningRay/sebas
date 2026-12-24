# frozen_string_literal: true

# 管理面 sessions.search 的唯一语义实现（M11.5-WP4 #974，契约
# transcript-full-text-search.md §4.4）：IPC 与 HTTP 复用同一服务层与 Commands
# 执行体，传输层只做编解码。
#
# 范围：全局 / 按 session_key 精确 / 按 agent_id（会话键第二段）/ 二者交集；
# 行集合由 Store#search_transcripts 单点返回（按 rank 升序、同分 id 倒序并回
# transcripts 表做真值校验）。本服务只读：不落账本、不触发 hook、不写 transcript。
require "json"
require "../../platform/store/store"
require "./command_params"
require "./result"

module Sebas
  module Admin
    module Service
      class TranscriptSearchService
        include CommandParams

        DEFAULT_LIMIT   =  20
        MAX_LIMIT       = 100
        MAX_QUERY_CHARS = 200
        EXCERPT_CHARS   = 300

        def initialize(@store : ::Sebas::Platform::Store::Store)
        end

        def search(params : Params) : Result
          query = parse_query(params)
          return query if query.is_a?(Result)
          session_key = parse_optional_string(params, "session_key")
          return session_key if session_key.is_a?(Result)
          agent_id = parse_optional_string(params, "agent_id")
          return agent_id if agent_id.is_a?(Result)
          limit = parse_limit(params)
          return limit if limit.is_a?(Result)
          offset = parse_offset(params)
          return offset if offset.is_a?(Result)
          execute(query, session_key, agent_id, limit, offset)
        end

        private def execute(query : String, session_key : String?, agent_id : String?,
                            limit : Int32, offset : Int32) : Result
          match = ::Sebas::Platform::Store::SearchText.to_match(query)
          indexed_through = @store.transcript_search_cursor.id
          rows = if match.empty?
                   [] of ::Sebas::Platform::Store::TranscriptRow
                 else
                   @store.search_transcripts(match, session_key, agent_id, limit + 1, offset)
                 end
          truncated = rows.size > limit
          visible = truncated ? rows.first(limit) : rows
          Result.ok({
            "query"           => JSON::Any.new(query),
            "scope"           => scope_json(session_key, agent_id),
            "indexed_through" => JSON::Any.new(indexed_through),
            "truncated"       => JSON::Any.new(truncated),
            "matches"         => JSON::Any.new(build_matches(visible, match)),
          })
        end

        private def parse_query(params : Params) : String | Result
          raw = params["query"]?
          return Result.invalid("query is required") unless raw
          value = raw.as_s?
          return Result.invalid("query must be a string") unless value
          return Result.invalid("query must not be blank") if value.strip.empty?
          if value.size > MAX_QUERY_CHARS
            return Result.invalid("query must be at most #{MAX_QUERY_CHARS} characters")
          end
          value
        end

        private def parse_optional_string(params : Params, key : String) : String? | Result
          raw = params[key]?
          return unless raw
          return if raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a string") unless value
          return Result.invalid("#{key} must not be blank") if value.strip.empty?
          value
        end

        private def parse_limit(params : Params) : Int32 | Result
          raw = params["limit"]?
          return DEFAULT_LIMIT if raw.nil? || raw.raw.nil?
          value = integer_value(raw)
          unless value && value >= 1 && value <= MAX_LIMIT
            return Result.invalid("limit must be an integer between 1 and #{MAX_LIMIT}")
          end
          value.to_i32
        end

        private def parse_offset(params : Params) : Int32 | Result
          raw = params["offset"]?
          return 0 if raw.nil? || raw.raw.nil?
          value = integer_value(raw)
          unless value && value >= 0 && value <= Int32::MAX
            return Result.invalid("offset must be a non-negative integer")
          end
          value.to_i32
        end

        private def integer_value(raw : JSON::Any) : Int64?
          raw.raw.as?(Int64) || raw.raw.as?(Int32).try(&.to_i64)
        end

        private def scope_json(session_key : String?, agent_id : String?) : JSON::Any
          JSON::Any.new({
            "session_key" => session_key ? JSON::Any.new(session_key) : JSON::Any.new(nil),
            "agent_id"    => agent_id ? JSON::Any.new(agent_id) : JSON::Any.new(nil),
          } of String => JSON::Any)
        end

        private def build_matches(rows : Array(::Sebas::Platform::Store::TranscriptRow),
                                  match : String) : Array(JSON::Any)
          sessions = {} of String => ::Sebas::Platform::Store::SessionQueryRow?
          rows.map do |row|
            session_row = session_row_for(sessions, row.session_key)
            item = {
              "cursor"         => JSON::Any.new(row.id),
              "session_key"    => JSON::Any.new(row.session_key),
              "agent_id"       => nullable(::Sebas::Platform::Store::SessionKey.agent_id(row.session_key)),
              "session_kind"   => nullable(session_row.try(&.kind)),
              "session_status" => nullable(session_row.try(&.status)),
              "role"           => JSON::Any.new(row.role),
              "created_at"     => JSON::Any.new(row.created_at),
              "excerpt"        => JSON::Any.new(excerpt(row.content, match)),
            }
            if source = row.source
              item["source"] = ::JSON.parse(source.to_json)
            end
            JSON::Any.new(item)
          end
        end

        # 会话键严格五段，第二段即 agent_id；异常键给出 null（不猜测）。
        private def session_row_for(cache : Hash(String, ::Sebas::Platform::Store::SessionQueryRow?),
                                    session_key : String) : ::Sebas::Platform::Store::SessionQueryRow?
          if cache.has_key?(session_key)
            cache[session_key]
          else
            loaded = @store.session_query_row(session_key)
            cache[session_key] = loaded
            loaded
          end
        end

        private def nullable(value : String?) : JSON::Any
          value ? JSON::Any.new(value) : JSON::Any.new(nil)
        end

        # E13 摘录：以首个命中短语在原文中的首次出现位置（字符下标）为中心取窗口；
        # 窗口含省略号总长不超过 EXCERPT_CHARS（300）字符，截断侧标 `…`；定位不到取
        # 正文头部（同样按上限截断并标 `…`）。
        private def excerpt(content : String, match : String) : String
          return content if content.size <= EXCERPT_CHARS
          center = first_phrase_index(content, match) || 0
          nominal = (center - EXCERPT_CHARS // 2).clamp(0, content.size - EXCERPT_CHARS)
          prefix = nominal > 0
          suffix = nominal + EXCERPT_CHARS < content.size
          raw_len = EXCERPT_CHARS - (prefix ? 1 : 0) - (suffix ? 1 : 0)
          raw_start = (center - raw_len // 2).clamp(0, content.size - raw_len)
          String.build do |io|
            io << '…' if prefix
            io << content[raw_start, raw_len]
            io << '…' if suffix
          end
        end

        # 规范化 MATCH 串的首个带引号短语（按查询顺序）；把短语 token 拼成允许
        # 标点/空白间隔的正则，在原文中定位首个命中（CJK 单字预切分可跨标点）。
        private def first_phrase_index(content : String, match : String) : Int32?
          phrase_match = match.match(/"([^"]*)"/)
          return unless phrase_match
          tokens = phrase_match[1].split(' ').reject(&.empty?)
          return if tokens.empty?
          pattern = tokens.map { |token| Regex.escape(token) }.join("[^\\p{L}\\p{N}]*")
          found = Regex.new(pattern, Regex::Options::IGNORE_CASE).match(content)
          found.try(&.begin(0))
        end
      end
    end
  end
end
