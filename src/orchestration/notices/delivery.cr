require "json"
require "../../platform/bus/inbound_sanitize"
require "../../platform/bus/message_source"
require "./types"

# notice 内部投递载荷（M12.6-WP2 #1066，契约 agent-broadcast-notices.md §5.3）：
# 每个目标一条 Delivery，channel_type=notice、peer=system、会话键
# agent:<to>:internal:notice:system、delivery_id=notice:<broadcast_id>:<agent_id>；
# 正文首行 System notice (<kind>/<severity>): <title>（无标题省略标题）、尾行
# [notice: <delivery_id>] [broadcast: <broadcast_id>] 标记。纯数据投影，不依赖
# Gateway/调度器；内容与来源字段走既有 UTF-8/控制字符清理口径。
module Sebas
  module Orchestration
    module Notices
      record Delivery,
        delivery_id : String,
        broadcast_id : String,
        agent_id : String,
        session_key : String,
        kind : String,
        severity : String,
        title : String?,
        body : String,
        source : String,
        created_at : String,
        content : String,
        payload : String do
        CHANNEL_TYPE = "notice"
        ACCOUNT_ID   = "internal"
        PEER         = "system"

        def channel_type : String
          CHANNEL_TYPE
        end

        def account_id : String
          ACCOUNT_ID
        end

        def peer : String
          PEER
        end

        def event_id : String
          delivery_id
        end

        def to_agent : String
          agent_id
        end

        def from_agent : String?
          nil
        end

        def expect_reply : Bool
          false
        end

        def expect_reply? : Bool
          false
        end

        def hops : Int64
          0_i64
        end

        # 写入 transcripts.source 的来源元数据（固定内部三元组；来源标记渲染
        # 由 MessageSource#tag 走既有清理/百分号编码，正文无法伪造边界）。
        def notice_source : ::Sebas::Platform::Bus::MessageSource
          ::Sebas::Platform::Bus::MessageSource.new(CHANNEL_TYPE, ACCOUNT_ID, PEER)
        end

        def message_source : ::Sebas::Platform::Bus::MessageSource
          notice_source
        end

        def self.build(broadcast : Broadcast, agent_id : String) : Delivery
          build(
            broadcast.broadcast_id, broadcast.kind, broadcast.severity, broadcast.title,
            broadcast.body, broadcast.source, broadcast.created_at, agent_id
          )
        end

        def self.build(row : BroadcastDelivery, broadcast : Broadcast) : Delivery
          build(broadcast, row.agent_id)
        end

        def self.build(broadcast : Broadcast, row : BroadcastDelivery) : Delivery
          build(row, broadcast)
        end

        def self.build(broadcast_id : String, kind : String, severity : String, title : String?,
                       body : String, source : String, created_at : String,
                       agent_id : String) : Delivery
          delivery_id = Validation.delivery_id(sanitize_line(broadcast_id), sanitize_line(agent_id))
          session_key = Validation.session_key(sanitize_line(agent_id))
          clean_kind = sanitize_line(kind)
          clean_severity = sanitize_line(severity)
          clean_title = title.try { |value| sanitize_line(value) }
          clean_title = nil if clean_title && clean_title.empty?
          clean_body = ::Sebas::Platform::Bus::InboundSanitize.text(body)
          clean_source = sanitize_line(source)
          clean_created_at = sanitize_line(created_at)
          clean_broadcast_id = sanitize_line(broadcast_id)
          clean_agent_id = sanitize_line(agent_id)
          content = render_content(clean_kind, clean_severity, clean_title, clean_body,
            delivery_id, clean_broadcast_id)
          payload = JSON.build do |json|
            json.object do
              json.field "kind", clean_kind
              json.field "event_id", delivery_id
              json.field "delivery_id", delivery_id
              json.field "channel_type", CHANNEL_TYPE
              json.field "account_id", ACCOUNT_ID
              json.field "peer", PEER
              json.field "session_key", session_key
              json.field "broadcast_id", clean_broadcast_id
              json.field "agent_id", clean_agent_id
              json.field "severity", clean_severity
              json.field "title", clean_title
              json.field "body", clean_body
              json.field "source", clean_source
              json.field "created_at", clean_created_at
              json.field "content", content
              json.field "expect_reply", false
            end
          end
          new(delivery_id, clean_broadcast_id, clean_agent_id, session_key, clean_kind,
            clean_severity, clean_title, clean_body, clean_source, clean_created_at,
            content, payload)
        end

        def self.from_broadcast(broadcast : Broadcast, agent_id : String) : Delivery
          build(broadcast, agent_id)
        end

        def self.from_payload(raw : String) : Delivery
          data = JSON.parse(raw)
          delivery_id = data["delivery_id"].as_s
          broadcast_id = data["broadcast_id"].as_s
          agent_id = data["agent_id"].as_s
          session_key = data["session_key"]?.try(&.as_s?) || Validation.session_key(agent_id)
          kind = sanitize_line(data["kind"].as_s)
          severity = sanitize_line(data["severity"].as_s)
          title = data["title"]?.try(&.as_s?)
          clean_title = title.try { |value| sanitize_line(value) }
          clean_title = nil if clean_title && clean_title.empty?
          body = ::Sebas::Platform::Bus::InboundSanitize.text(data["body"].as_s)
          source = sanitize_line(data["source"]?.try(&.as_s?) || "")
          created_at = sanitize_line(data["created_at"]?.try(&.as_s?) || "")
          content = data["content"]?.try(&.as_s?)
          content = render_content(kind, severity, clean_title, body, delivery_id, broadcast_id) unless content
          new(delivery_id, broadcast_id, agent_id, session_key, kind, severity, clean_title,
            body, source, created_at, content, raw)
        end

        def self.render_content(kind : String, severity : String, title : String?, body : String,
                                delivery_id : String, broadcast_id : String) : String
          clean_kind = sanitize_line(kind)
          clean_severity = sanitize_line(severity)
          clean_title = title.try { |value| sanitize_line(value) }
          header = "System notice (#{clean_kind}/#{clean_severity}):"
          header += " #{clean_title}" if clean_title && !clean_title.empty?
          clean_body = ::Sebas::Platform::Bus::InboundSanitize.text(body)
          lines = [
            header,
            clean_body,
            "[notice: #{sanitize_line(delivery_id)}] [broadcast: #{sanitize_line(broadcast_id)}]",
          ]
          ::Sebas::Platform::Bus::InboundSanitize.text(lines.join("\n"))
        end

        # 单行字段清理：scrub 非法 UTF-8，CR/LF/控制字符与行分隔符替换为空格并 trim。
        def self.sanitize_line(value : String) : String
          clean = ::Sebas::Platform::Bus::InboundSanitize.text(value)
          out = String.build do |io|
            pending_space = false
            clean.each_char do |char|
              if char.whitespace? || char == '\r' || char == '\n' || char.control? ||
                 char.ord == 0x2028 || char.ord == 0x2029
                pending_space = true
              else
                io << ' ' if pending_space && io.bytesize > 0
                io << char
                pending_space = false
              end
            end
          end
          out.strip
        end
      end
    end
  end
end
