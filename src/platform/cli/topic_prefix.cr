# frozen_string_literal: true

# turn 前缀组装（M4x-TopicSeg-WP3 #541，契约 topic-segment-compaction.md §5）。
#
# `Gateway#agent_turn` 的 history 重建处调用本模块：有 sealed 段时 history =
# 「最近 N 段摘要列表（一条 system 消息）+ 当前 open 段原文」；无 sealed 段或
# 分身会话退回现状（全部原文按 window 截尾）。拼接由宿主完成，不经插件
# （§12.11 compact 钩子首版仅 observe，不 veto/替换）；这是 #159 ContextBuilder
# 的内置默认实现，不抽扩展点。
#
# N（`prefix_segments`，契约 §7.2 默认 3，超出 N 的更老段不进前缀）的 per-agent
# 配置面 `agents.<id>.compaction.prefix_segments` 随 WP2 #540 的 compaction
# 配置块落地；本包先以固定默认值交付组装与 N 截断语义，接缝是 gateway 侧的
# 单一取值口（`DEFAULT_PREFIX_SEGMENTS` 的唯一消费点）。
module Sebas
  module Platform
    module CLI
      module TopicPrefix
        # §7.2 默认（2026-12-04 定稿）；per-agent 覆盖随 #540 配置块接线
        DEFAULT_PREFIX_SEGMENTS = 3

        # §5.1 摘要列表的引导句
        TOPIC_SUMMARY_HEADER = "以下是本会话近期的话题摘要，仅供你判断是否需要回顾细节。"

        # 摘要列表消息（§5.1 形态：段标识 + 主题 + 摘要 + 未决项标注）。
        # segments 传最近 N 段、seq 升序（调用方负责截取，本方法只做升序整理）；
        # 空 = 无 sealed 段，返回 nil（退回现状）。§5.1 示例中的 session.topic_read
        # 提示句不在此注入——该工具随 WP4 #542 落地，此前不给模型宣传不存在的工具。
        def self.summary_message(segments : Array(::Sebas::Platform::Store::TopicSegment)) : ::Sebas::Providers::Message?
          return if segments.empty?
          lines = [TOPIC_SUMMARY_HEADER]
          segments.sort_by(&.seq).each do |seg|
            lines << "##{seg.seq} · #{seg.topic_title || "（无主题）"}"
            pending = seg.has_open_items ? "有" : "无"
            lines << "  #{seg.summary_text || "（摘要未生成）"}；未决：#{pending}。"
          end
          ::Sebas::Providers::Message.new("system", lines.join("\n"))
        end

        # history 组装。transcript_rows 为本会话全部原文；open_first_id 是当前
        # open 段的段首（无 open 段传 nil——原文全部落在已封段，不进前缀）。
        # 「异常长按 token 预算截尾部」沿用 memory.window 语义：取最新 window 条。
        def self.build(kind : String, sealed : Array(::Sebas::Platform::Store::TopicSegment),
                       transcript_rows : Array(::Sebas::Platform::Store::TranscriptRow),
                       open_first_id : Int64?, window : Int32) : Array(::Sebas::Providers::Message)
          # 分身（§4.3）或无 sealed 段：退回现状——全部原文截尾 window，行为不变
          if kind == ::Sebas::Platform::Store::TOPIC_SEGMENT_SKIP_KIND || sealed.empty?
            return transcript_messages(transcript_rows.last(window))
          end
          messages = [] of ::Sebas::Providers::Message
          if summary = summary_message(sealed)
            messages << summary
          end
          original_rows = open_first_id ? transcript_rows.select(&.id.>=(open_first_id)) : [] of ::Sebas::Platform::Store::TranscriptRow
          messages + transcript_messages(original_rows.last(window))
        end

        # 原文行 → provider 消息（既有映射：agent → assistant；tool 行转 user，
        # 内容自带 "tool:" 前缀——HttpProvider 只序列化 role/content，tool 角色
        # 无 tool_call_id 支撑会破坏后续对话）。gateway 原内联逻辑收编于此，
        # 退回现状与新前缀共用同一映射。
        def self.transcript_messages(rows : Array(::Sebas::Platform::Store::TranscriptRow)) : Array(::Sebas::Providers::Message)
          rows.map do |row|
            role = case row.role
                   when "agent" then "assistant"
                   when "tool"  then "user"
                   else              row.role
                   end
            ::Sebas::Providers::Message.new(role, row.content)
          end
        end
      end
    end
  end
end
