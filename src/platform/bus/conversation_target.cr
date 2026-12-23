require "json"
require "./message_source"

module Sebas
  module Platform
    module Bus
      # 渠道无关的会话目标：把平台事件里的目的地、作者和线程显式分开。
      # 不参与路由 / 绑定 / 出站；适配器构造它，再转成 InboundMessage。
      struct ConversationTarget
        include ::JSON::Serializable

        CONVERSATION_TYPES = {"p2p", "group", "local", "unknown"}
        DIRECT_TYPES       = {
          "email"  => "p2p",
          "weixin" => "p2p",
          "tui"    => "local",
        }
        PREFIX_TYPES = {
          "lark"     => [{"oc_", "group"}, {"ou_", "p2p"}],
          "slack"    => [{"D", "p2p"}, {"C", "group"}, {"G", "group"}],
          "telegram" => [{"-", "group"}],
          "qqbot"    => [{"group:", "group"}, {"c2c:", "p2p"}],
          "dingtalk" => [{"group:", "group"}, {"c2c:", "p2p"}],
        }

        getter channel_type : String
        getter account_id : String
        getter conversation_type : String
        getter conversation_id : String
        getter thread_id : String?
        getter sender_id : String?
        getter message_id : String?

        def initialize(
          @channel_type : String,
          @account_id : String,
          @conversation_type : String,
          @conversation_id : String,
          @thread_id : String? = nil,
          @sender_id : String? = nil,
          @message_id : String? = nil,
        )
          unless CONVERSATION_TYPES.includes?(@conversation_type)
            raise ArgumentError.new("invalid conversation_type: #{@conversation_type}")
          end
        end

        # 已知平台标识的单点分类；仅作缺失旧 source 时的回退，不猜未知渠道。
        def self.classify(channel_type : String, peer : String) : String
          if direct = DIRECT_TYPES[channel_type]?
            return direct
          end
          if rules = PREFIX_TYPES[channel_type]?
            rules.each do |prefix, expected|
              return expected if peer.starts_with?(prefix)
            end
          end
          # telegram 正数 peer 是私聊，负数由前缀表归为群聊。
          return "p2p" if channel_type == "telegram" && peer.matches?(/\A\d+\z/)
          "unknown"
        end

        # 平台原始类型统一为四个值；无法确定一律 unknown。
        def self.normalize_conversation_type(raw : String?) : String
          case raw.try(&.strip.downcase)
          when "p2p", "private", "single"       then "p2p"
          when "group", "supergroup", "channel" then "group"
          when "local"                          then "local"
          else                                       "unknown"
          end
        end

        def self.from_message(event : InboundMessage) : ConversationTarget
          context = event.source
          conversation_type = if raw_type = context.try(&.conversation_type)
                                normalize_conversation_type(raw_type)
                              else
                                classify(event.channel_type, event.peer)
                              end
          new(
            channel_type: event.channel_type,
            account_id: event.account_id,
            conversation_type: conversation_type,
            conversation_id: event.peer,
            thread_id: context.try(&.thread_id),
            sender_id: context.try(&.sender_id),
            message_id: event.message_id,
          )
        end

        def to_inbound(
          event_id : String,
          content : String,
          *,
          team_id : String? = nil,
          ts : String? = nil,
          subject : String? = nil,
        ) : InboundMessage
          InboundMessage.new(
            event_id: event_id,
            channel_type: channel_type,
            account_id: account_id,
            peer: conversation_id,
            content: content,
            message_id: message_id,
            team_id: team_id,
            ts: ts,
            source: SourceContext.new(
              conversation_type: conversation_type,
              sender_id: sender_id,
              thread_id: thread_id,
              subject: subject,
            ),
          )
        end
      end
    end
  end
end
