# frozen_string_literal: true

require "./registry"
require "../agents/transcript_messages"
require "../platform/store/store"

# 话题段取回工具（M4x-TopicSeg-WP4 #542，契约 topic-segment-compaction.md §6）。
#
# - `session.topics`（§6.1）：列出本会话各 **sealed** 段的摘要与标识（seq 倒序，
#   默认 20）——「含超出前缀 N 的更老段」的入口；open 段是当前上下文本身，不列出。
# - `session.topic_read`（§6.2）：按 seq 取该段原文，id 升序；sealed 段取
#   [first, last] 范围，open 段取段首之后全部（WP1 口径：open 无尾、取原文用
#   id ≥ first）。
# - 超长段分页：`max_entries` 限制本次条数并在头部报总条数；翻页用可选
#   `after_id`（上一页最后一条的 id）——契约 §6.2 只写「可多次分页调用」未定
#   参数，这里取最小实现，首版无自动摘要嵌套。
#
# 两者均为只读（Risk::Low / SideEffect::ReadOnly）。越权口径同 SessionReadTool：
# 模型提供的 session_key 与上下文不符即拒绝（跨会话段摘要与原文是他人隐私面）。
# WP3 的前缀组装不预注入 topic_read 提示句（工具当时不存在）；本包合入后工具经
# Registry#describe 进入 system 前缀的工具清单，模型据此自主调用。
module Sebas
  module Tools
    class SessionTopicsTool < Tool
      DEFAULT_LIMIT = 20

      def initialize
        super("session.topics",
          "List topic segments of the current session (seq / title / time range / summary), newest first",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        key = args["session_key"]?.try(&.as_s?) || ctx.session_key
        return ToolResult.fail("session.topics 仅可读取当前会话", "scope_denied", ErrorCategory::Permanent) unless key == ctx.session_key
        limit = DEFAULT_LIMIT
        if raw = args["limit"]?
          value = raw.as_i?
          return ToolResult.fail("session.topics limit 必须为正整数", "invalid_args", ErrorCategory::Permanent) unless value && value.positive?
          limit = value
        end

        segments = ::Sebas::Platform::Store::TopicSegmentView.list(ctx.store, key, limit).sealed
        return ToolResult.success("(no topic segments)") if segments.empty?
        lines = segments.map do |segment|
          title = segment.topic_title || "（无主题）"
          pending = segment.has_open_items ? "有" : "无"
          summary = segment.summary_text || "（摘要未生成）"
          "##{segment.seq} · #{title} · #{segment.created_at} -> #{segment.sealed_at}\n" \
          "  摘要：#{summary}；未决：#{pending}。"
        end
        ToolResult.success(lines.join("\n"))
      end
    end

    class SessionTopicReadTool < Tool
      def initialize
        super("session.topic_read",
          "Read transcript entries of one topic segment of the current session by seq (id ascending)",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        key = args["session_key"]?.try(&.as_s?) || ctx.session_key
        return ToolResult.fail("session.topic_read 仅可读取当前会话", "scope_denied", ErrorCategory::Permanent) unless key == ctx.session_key
        seq = args["seq"]?.try(&.as_i?)
        return ToolResult.fail("session.topic_read 需要 seq（段标识，见 session.topics）", "invalid_args", ErrorCategory::Permanent) if seq.nil?
        return ToolResult.fail("session.topic_read seq 非法：#{seq}", "invalid_args", ErrorCategory::Permanent) unless seq.positive?
        max_entries = parse_max_entries(args)
        return ToolResult.fail("session.topic_read max_entries 必须为正整数", "invalid_args", ErrorCategory::Permanent) if max_entries.nil?

        segment = ::Sebas::Platform::Store::TopicSegmentView.find(ctx.store, key, seq.to_i32)
        return ToolResult.fail("会话无此话题段：seq=#{seq}", "topic_not_found", ErrorCategory::Permanent) if segment.nil?
        page_result(ctx.store, key, segment, args, max_entries)
      end

      private def parse_max_entries(args : JSON::Any) : Int32?
        raw = args["max_entries"]?
        return 0 if raw.nil?
        value = raw.as_i?
        return if value.nil? || !value.positive?
        value
      end

      # 取段内一页原文：sealed 段取 [first, last]，open 段取段首之后全部；
      # after_id 夹到段内下界（显式游标小于段首时按段首，防止更早段原文混入），
      # 高于段尾自然取空页；「共 N 条」恒为段总条数，翻页游标由调用方回传后
      # 取下一批；空页区分「空段」与「游标之后无更多」。
      private def page_result(store : ::Sebas::Platform::Store::Store, key : String,
                              segment : ::Sebas::Platform::Store::TopicSegment,
                              args : JSON::Any, max_entries : Int32) : ToolResult
        floor = segment.first_transcript_id - 1
        segment_rows = ::Sebas::Platform::Store::TopicSegmentView.transcripts_in_segment(store, key, segment)
        total = segment_rows.size
        after_id = args["after_id"]?.try(&.as_i64?) || floor
        after_id = floor if after_id < floor
        page = segment_rows.select { |row| row.id > after_id }
        page = page.first(max_entries) if max_entries.positive? && page.size > max_entries
        page = ::Sebas::Agents::TranscriptMessages.enrich(page, store)
        header = header_for(segment, total, page)
        return ToolResult.success("#{header}（空段）") if page.empty? && total.zero?
        return ToolResult.success("#{header}（游标之后无更多原文）") if page.empty?
        body = page.map { |row| "#{::Sebas::Agents::TranscriptMessages.label(row)}: #{row.content}" }.join("\n")
        ToolResult.success("#{header}\n#{body}")
      end

      private def header_for(segment : ::Sebas::Platform::Store::TopicSegment,
                             total : Int32, page : Array(::Sebas::Platform::Store::TranscriptRow)) : String
        header = if segment.status == "open"
                   "段 ##{segment.seq} 未封口（取段首之后全部原文）：共 #{total} 条"
                 else
                   "段 ##{segment.seq} [#{segment.first_transcript_id}..#{segment.last_transcript_id}]：共 #{total} 条"
                 end
        if !page.empty? && page.size < total
          header += "，本次返回 #{page.size} 条；用 after_id=#{page.last.id} 取下一页"
        end
        header
      end
    end
  end
end
