# frozen_string_literal: true

require "json"
require "./registry"
require "../agents/transcript_messages"
require "../platform/store/store"
require "../platform/store/search_text"

# 会话内全文检索工具（M11.5-WP3 #973，契约 transcript-full-text-search.md §4.4）：
# 只读，范围固定为 ToolContext#session_key；模型传 session_key 且与上下文不符即
# scope_denied（与 session.read 同口径）。输出每行
# `#<cursor> <created_at> [role] <来源标记>: <摘录>`：cursor 即 transcripts.id；
# 来源标记与 session.read 同源（MessageSource#tag，时刻已在行首故不带 time）；
# 摘录以首个命中短语在原文中的首次出现位置为中心取 ≤300 字符窗口，截断处标 `…`，
# 定位不到取正文头部；排序由 Store#search_transcripts 保证（rank 升序、同分 id 倒序）。
module Sebas
  module Tools
    class SessionSearchTool < Tool
      DEFAULT_LIMIT =  10
      MAX_LIMIT     =  20
      MAX_QUERY     = 200
      EXCERPT_CHARS = 300

      def initialize
        super("session.search",
          "Full-text search over transcript entries of the current session (FTS5)",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        key = args["session_key"]?.try(&.as_s?) || ctx.session_key
        unless key == ctx.session_key
          return ToolResult.fail("session.search 仅可检索当前会话", "scope_denied", ErrorCategory::Permanent)
        end
        query = args["query"]?.try(&.as_s?)
        return ToolResult.fail("session.search 需要 query", "invalid_args", ErrorCategory::Permanent) unless query
        if query.size > MAX_QUERY
          return ToolResult.fail("session.search query 不得超过 #{MAX_QUERY} 字符",
            "invalid_args", ErrorCategory::Permanent)
        end
        limit = DEFAULT_LIMIT
        if raw_limit = args["limit"]?
          value = raw_limit.as_i?
          unless value && value >= 1 && value <= MAX_LIMIT
            return ToolResult.fail("session.search limit 必须为 1..#{MAX_LIMIT} 的整数",
              "invalid_args", ErrorCategory::Permanent)
          end
          limit = value
        end

        match = ::Sebas::Platform::Store::SearchText.to_match(query)
        return ToolResult.success("(no results)") if match.empty?
        rows = ctx.store.search_transcripts(match, session_key: ctx.session_key, limit: limit, offset: 0)
        return ToolResult.success("(no results)") if rows.empty?
        rows = ::Sebas::Agents::TranscriptMessages.enrich(rows, ctx.store)
        ToolResult.success(rows.map { |row| format_row(row, match) }.join("\n"))
      end

      # 摘录窗口（E13）：以首个命中短语的首次出现位置为中心，含省略号总长 ≤300 字符。
      def self.excerpt(content : String, match : String) : String
        return sanitize_newlines(content) if content.size <= EXCERPT_CHARS
        if found = phrase_position(content, match)
          position, length = found
          window = EXCERPT_CHARS - 2
          start = position - (window - length) // 2
          start = 0 if start < 0
          max_start = content.size - window
          start = max_start if start > max_start
          prefix = start > 0 ? "…" : ""
          suffix = start + window < content.size ? "…" : ""
          "#{prefix}#{sanitize_newlines(content[start, window])}#{suffix}"
        else
          "#{sanitize_newlines(content[0, EXCERPT_CHARS - 1])}…"
        end
      end

      # 从 SearchText.to_match 生成的短语串中按查询顺序取首个能定位到原文的短语；
      # 每短语去掉 CJK 预切分插入的空格后匹配原文，先精确、后大小写不敏感。
      private def self.phrase_position(content : String, match : String) : Tuple(Int32, Int32)?
        match.scan(/"([^"]*)"/).each do |found|
          candidate = found[1].delete(' ')
          next if candidate.empty?
          if index = content.index(candidate)
            return {index, candidate.size}
          end
          if found_match = /(?i:#{Regex.escape(candidate)})/.match(content)
            return {found_match.begin, found_match.end - found_match.begin}
          end
        end
        nil
      end

      private def self.sanitize_newlines(text : String) : String
        text.gsub(/\r?\n/, " ")
      end

      private def format_row(row : ::Sebas::Platform::Store::TranscriptRow, match : String) : String
        source = row.source.try(&.tag)
        source_part = source ? " #{source}" : ""
        "##{row.id} #{row.created_at} [#{row.role}]#{source_part}: " \
        "#{SessionSearchTool.excerpt(row.content, match)}"
      end
    end
  end
end
