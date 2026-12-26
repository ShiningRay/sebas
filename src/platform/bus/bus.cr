# 事件总线（M0-WP5）：有界 Channel，事件显式携带账号上下文（design.md §4.1，B3 反向断言：
# 无全局单 Loop；autobot B4 教训——事件从 day one 带账号维度）
require "json"
require "../../log"
require "./message_source"
require "./conversation_target"
require "./inbound_sanitize"

module Sebas
  module Platform
    module Bus
      Log = Sebas::Log.for("bus")

      # 入站消息事件：requestId = 渠道侧事件 ID（幂等三件套提交级，§7.3）
      # message_id（M3-WP7 扩展点定稿，m8 提案 §4.1）：渠道侧消息定位 ID
      # （Telegram 的 message.message_id 等）。尾置默认 nil——旧适配器五参构造零改动。
      # team_id / ts（M8.1-WP1 扩展点定稿 #235，m8 提案 §5.7）：Slack 的 workspace
      # 归属与消息时间戳（既是消息定位 ID 也是 thread 回复锚点）；`channel` 由 peer
      # 承载（§5.7 明确 channel 层即 peer）。尾置默认 nil——旧适配器与旧 intent
      # payload 反序列化零改动。
      # source（来源元数据）：适配器选填的会话形态 / 作者 / 标题（见 MessageSource），
      # 落转录时与三元组合成完整来源。尾置默认 nil，同上零改动。
      record InboundMessage,
        event_id : String,
        channel_type : String,
        account_id : String,
        peer : String,
        content : String,
        message_id : String? = nil,
        team_id : String? = nil,
        ts : String? = nil,
        source : SourceContext? = nil do
        include ::JSON::Serializable

        def conversation_target : ConversationTarget
          ConversationTarget.from_message(self)
        end
      end

      # 入站统一 sanitize：content、source.subject、source.sender_name 的非法
      # UTF-8 替换为 U+FFFD；合法内容逐字节不变（返回原对象，避免无谓复制）。
      module InboundSanitize
        def self.message(event : InboundMessage) : InboundMessage
          content = event.content
          changed = false
          unless content.valid_encoding?
            content = text(content)
            changed = true
          end
          source = event.source
          if ctx = source
            subject = ctx.subject
            sender = ctx.sender_name
            source_changed = false
            if subject && !subject.valid_encoding?
              subject = text(subject)
              source_changed = true
            end
            if sender && !sender.valid_encoding?
              sender = text(sender)
              source_changed = true
            end
            if source_changed
              source = SourceContext.new(ctx.conversation_type, ctx.sender_id, ctx.thread_id, subject, sender)
              changed = true
            end
          end
          return event unless changed
          InboundMessage.new(
            event.event_id, event.channel_type, event.account_id, event.peer, content,
            event.message_id, event.team_id, event.ts, source
          )
        end

        def self.sanitize(event : InboundMessage) : InboundMessage
          message(event)
        end
      end

      # 账号生命周期事件（连接断开/恢复、token 失效等，§7.1 触发源之一；M1 起填充）
      # previous_kind（M12.6-WP4 #1068）：健康状态迁移的前一状态；尾置可选默认 nil，
      # 旧四参构造与旧 JSON（无该键）保持兼容；首次迁移未知记 nil（通知侧按 unknown）。
      record AccountEvent,
        event_id : String,
        channel_type : String,
        account_id : String,
        kind : String,
        previous_kind : String? = nil do
        include ::JSON::Serializable
      end

      # 事件联合（autobot bus/events.cr:122 先例：union alias + case/in 分派）
      alias Event = InboundMessage | AccountEvent

      class Bus
        getter capacity : Int32

        @channel : Channel(Event)

        def initialize(capacity : Int32 = 100)
          raise ArgumentError.new("bus capacity must be positive") unless capacity.positive?
          @capacity = capacity
          @channel = Channel(Event).new(capacity)
        end

        # 满时 send 阻塞 = 协作式背压（§4.2：buffered Channel，无需锁）
        def publish(event : Event) : Nil
          published = event
          if message = event.as?(InboundMessage)
            clean = InboundSanitize.message(message)
            published = clean
            log_inbound_debug(clean)
          end
          @channel.send(published)
        end

        # 入站消息的 debug 摘要。放在入总线前：早于 Binding / admission 判断，
        # 没有匹配绑定而被丢弃的消息也能看到。只在 debug 级求值；正文仍走
        # debug_text 截断并转义成单行。
        #
        # peer 是对话目标：Lark 群聊为 oc_<chat_id>、私聊为 ou_<open_id>；
        # sender_id 是消息作者：Lark 为 ou_<open_id>。两者都是平台原始内部 ID。
        private def log_inbound_debug(message : InboundMessage) : Nil
          Log.debug do
            target = message.conversation_target
            fields = [
              "channel=#{message.channel_type}",
              "account=#{message.account_id}",
              "peer=#{message.peer}",
              "conversation_type=#{target.conversation_type}",
              "sender_id=#{target.sender_id || "-"}",
              "event_id=#{message.event_id}",
              "message_id=#{message.message_id || "-"}",
            ]
            if thread_id = target.thread_id
              fields << "thread_id=#{thread_id}"
            end
            if team_id = message.team_id
              fields << "team_id=#{team_id}"
            end
            if ts = message.ts
              fields << "ts=#{ts}"
            end
            if subject = message.source.try(&.subject)
              fields << "subject=#{::Sebas.debug_text(subject, 120)}"
            end
            "inbound message (#{fields.join(' ')}): #{::Sebas.debug_text(message.content)}"
          end
        end

        def receive : Event
          @channel.receive
        end

        # 消费循环可停机（select + timeout 先例：autobot bus/queue.cr:32-43）
        def receive?(timeout : Time::Span? = nil) : Event?
          if timeout
            select
            when event = @channel.receive
              event
            when timeout timeout
              nil
            end
          else
            @channel.receive?
          end
        end

        def close : Nil
          @channel.close
        end
      end
    end
  end
end
