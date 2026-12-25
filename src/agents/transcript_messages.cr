# 转写行 → provider 消息（来源元数据随行渲染）：主 turn 历史（TopicPrefix）与
# fork 快照（SnapshotBuilder）共用的唯一映射——两处此前各写一份且口径不一
# （快照不转 tool 角色）。
#
# - role：agent → assistant、tool → user（HttpProvider 只序列化 role/content，
#   tool 角色无 tool_call_id 支撑会破坏后续对话），其余原样；
# - content：带来源的行前置首行来源标记（`[source channel=… …]`），正文原样
#   跟在后面；无来源的行内容不变。
require "../platform/store/store"
require "../providers/providers"
require "../channels/name_lookup"

module Sebas
  module Agents
    module TranscriptMessages
      def self.role_for(role : String) : String
        case role
        when "agent" then "assistant"
        when "tool"  then "user"
        else              role
        end
      end

      def self.content_for(row : ::Sebas::Platform::Store::TranscriptRow) : String
        source = row.source
        return row.content unless source
        source.tag(row.created_at) + "\n" + row.content
      end

      def self.build(row : ::Sebas::Platform::Store::TranscriptRow) : Providers::Message
        Providers::Message.new(role_for(row.role), content_for(row))
      end

      def self.build(rows : Array(::Sebas::Platform::Store::TranscriptRow)) : Array(Providers::Message)
        rows.map { |row| build(row) }
      end

      # 工具回读的行首（session.read / session.topic_read）：`[时刻] role`，带
      # 来源的行附来源标记（时刻已在前，不重复）
      def self.label(row : ::Sebas::Platform::Store::TranscriptRow) : String
        prefix = "[#{row.created_at}] #{row.role}"
        source = row.source
        source ? "#{prefix} #{source.tag}" : prefix
      end

      # 给带来源、尚无人名（sender_name）的行补平台昵称（缓存命中才补，未命中
      # 触发后台刷新并回退 ID）。只改渲染前的内存行，不回写 transcripts；
      # 供主 turn 历史、工具回读与 fork 快照统一调用。
      def self.enrich(row : ::Sebas::Platform::Store::TranscriptRow,
                      store : ::Sebas::Platform::Store::Store) : ::Sebas::Platform::Store::TranscriptRow
        source = row.source
        return row unless source
        return row if (existing = source.sender_name) && !existing.strip.empty?
        sender_id = source.sender_id
        return row if sender_id.nil? || sender_id.empty?
        name = ::Sebas::Channels::NameLookup.name_for(store, source.channel, source.account,
          ::Sebas::Channels::NameLookup::USER, sender_id)
        return row unless name
        name = name.strip
        return row if name.empty?
        row.copy_with(source: source.copy_with(sender_name: name))
      end

      def self.enrich(rows : Array(::Sebas::Platform::Store::TranscriptRow),
                      store : ::Sebas::Platform::Store::Store) : Array(::Sebas::Platform::Store::TranscriptRow)
        rows.map { |row| enrich(row, store) }
      end
    end
  end
end
