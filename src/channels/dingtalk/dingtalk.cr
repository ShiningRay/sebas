# 钉钉 Stream 运行时（M10.3-WP2 #888；dingtalk-channel-onboarding.md §6、§8）。
#
# 本文件只放协议常量与纯函数（字段归一、peer 编码、ACK 帧、endpoint 校验），
# 长连接与仓储在 stream_longconn.cr / platform/store/dingtalk_store.cr。
require "json"
require "uri"

module Sebas
  module Channels
    module Dingtalk
      CHANNEL_TYPE = "dingtalk"
      API_BASE     = "https://api.dingtalk.com"
      OPEN_PATH    = "/v1.0/gateway/connections/open"
      BOT_TOPIC    = "/v1.0/im/bot/messages/get"

      # connections/open 返回的 endpoint 只允许官方 WSS 主机（协议文档与 WP1
      # 探测/真机示例的两处官方落名）。只认 wss + 443/默认端口，拒绝 userinfo。
      ALLOWED_WSS_HOSTS = [
        "wss-open-connection.dingtalk.com",
        "wss-api.dingtalk.com",
      ]

      class StreamError < ::Exception; end

      class MissingCredentialError < StreamError; end

      class EndpointNotAllowedError < StreamError; end

      class StreamOpenError < StreamError; end

      class GenerationStopped < StreamError; end

      # 归一后的机器人消息。raw 为剔除 sessionWebhook 的回调 data JSON。
      record NormalizedInbound,
        event_id : String,
        msg_id : String,
        peer : String,
        chat_type : String,
        conversation_id : String,
        conversation_type : Int32,
        sender_staff_id : String,
        sender_corp_id : String?,
        sender_nick : String?,
        robot_code : String?,
        content : String,
        raw : String,
        session_webhook : String?,
        session_webhook_expired_time : Int64?

      # 前置入站闸：(normalized, replay) -> 是否允许落 inbox 并发布 Bus。
      # 网关注入钉钉配对协调器；nil = 既有 #888 行为（直接落库/发布）。
      alias InboundGate = Proc(NormalizedInbound, Bool, Bool)

      def self.event_id(account_id : String, msg_id : String) : String
        "dingtalk:#{account_id}:#{msg_id}"
      end

      # 字段对应关系锁定（官方机器人消息回调描述 + 契约 §6）：
      # - conversationType 1 单聊 / 2 群聊（协议可能给字符串或数字）；
      # - 发送者 senderStaffId；群聊 peer=conversationId，且只收 isInAtList=true；
      # - 两种 peer 分别加 c2c:/group: 前缀，避免相同 ID 串聊；
      # - msgId 必需且作 event_id 尾段；msgtype 仅支持 text/markdown；
      # - sessionWebhook 从 raw 中剔除，只经 vault 加密保存。
      def self.normalize_inbound(account_id : String, data : ::JSON::Any) : NormalizedInbound?
        hash = data.as_h?
        return unless hash

        conversation_type = conversation_type_for(hash) || return

        msg_id = string_value(hash["msgId"]?)
        return if msg_id.empty?
        sender = string_value(hash["senderStaffId"]?)
        return if sender.empty?
        conversation_id = string_value(hash["conversationId"]?)
        peer_result = peer_info(hash, conversation_type, sender, conversation_id) || return
        peer = peer_result[0]
        chat_type = peer_result[1]

        msgtype = string_value(hash["msgtype"]?).downcase
        return unless msgtype.empty? || msgtype == "text" || msgtype == "markdown"

        content = extract_content(hash)
        return if content.strip.empty?
        raw, webhook, expiry = webhook_payload(hash)

        NormalizedInbound.new(
          event_id: event_id(account_id, msg_id),
          msg_id: msg_id,
          peer: peer,
          chat_type: chat_type,
          conversation_id: conversation_id,
          conversation_type: conversation_type,
          sender_staff_id: sender,
          sender_corp_id: optional_string(hash["senderCorpId"]?),
          sender_nick: optional_string(hash["senderNick"]?),
          robot_code: optional_string(hash["robotCode"]?),
          content: content,
          raw: raw,
          session_webhook: webhook,
          session_webhook_expired_time: expiry,
        )
      end

      private def self.conversation_type_for(hash : Hash(String, ::JSON::Any)) : Int32?
        value = int_value(hash["conversationType"]?)
        return unless value
        (value == 1 || value == 2) ? value.to_i32 : nil
      end

      private def self.peer_info(hash : Hash(String, ::JSON::Any), conversation_type : Int32,
                                 sender : String, conversation_id : String) : {String, String}?
        if conversation_type == 2
          return if conversation_id.empty?
          return unless hash["isInAtList"]?.try(&.as_bool?) == true
          {"group:#{conversation_id}", "group"}
        else
          {"c2c:#{sender}", "p2p"}
        end
      end

      private def self.webhook_payload(hash : Hash(String, ::JSON::Any)) : {String, String?, Int64?}
        sanitized = hash.dup
        sanitized.delete("sessionWebhook")
        webhook = hash["sessionWebhook"]?.try(&.as_s?).presence
        expiry = int_value(hash["sessionWebhookExpiredTime"]?)
        {::JSON::Any.new(sanitized).to_json, webhook, expiry}
      end

      def self.extract_content(hash : Hash(String, ::JSON::Any)) : String
        text = hash["text"]?
        if text.is_a?(::JSON::Any) && (th = text.as_h?)
          if value = th["content"]?.try(&.as_s?)
            return value
          end
        end
        markdown = hash["markdown"]?
        if markdown.is_a?(::JSON::Any) && (mh = markdown.as_h?)
          if value = mh["text"]?.try(&.as_s?).presence || mh["content"]?.try(&.as_s?).presence
            return value
          end
        end
        hash["content"]?.try(&.as_s?) || ""
      end

      # SYSTEM ping 的响应：回传 data.opaque，code=200，按 messageId 关联。
      def self.ack_frame(message_id : String, data : Hash(String, ::JSON::Any)) : String
        ::JSON.build do |json|
          json.object do
            json.field "code", 200
            json.field "message", "OK"
            json.field "headers" do
              json.object do
                json.field "contentType", "application/json"
                json.field "messageId", message_id unless message_id.empty?
              end
            end
            json.field "data", ::JSON::Any.new(data).to_json
          end
        end
      end

      def self.ping_ack(message_id : String, opaque : ::JSON::Any?) : String
        value = opaque || ::JSON::Any.new("")
        ack_frame(message_id, {"opaque" => value})
      end

      def self.callback_ack(message_id : String) : String
        ack_frame(message_id, {"response" => ::JSON::Any.new(nil)})
      end

      # 校验 endpoint 并拼一次性 ticket。错误消息不回显 endpoint/ticket。
      def self.wss_url(endpoint : String, ticket : String) : String
        uri = begin
          URI.parse(endpoint)
        rescue URI::Error
          raise EndpointNotAllowedError.new("dingtalk stream endpoint invalid")
        end
        host = uri.host.to_s.downcase
        allowed = uri.scheme == "wss" &&
                  ALLOWED_WSS_HOSTS.includes?(host) &&
                  uri.user.nil? && uri.password.nil? &&
                  (uri.port.nil? || uri.port == 443) &&
                  uri.fragment.nil?
        raise EndpointNotAllowedError.new("dingtalk stream endpoint host not allowed") unless allowed
        raise StreamOpenError.new("dingtalk stream ticket missing") if ticket.empty?

        separator = endpoint.includes?("?") ? "&" : "?"
        "#{endpoint}#{separator}ticket=#{URI.encode_www_form(ticket)}"
      end

      def self.string_value(node : ::JSON::Any?) : String
        node.try(&.as_s?) || ""
      end

      def self.optional_string(node : ::JSON::Any?) : String?
        node.try(&.as_s?).presence
      end

      # 兼容平台把大整数/枚举给成字符串或数字两种 JSON 形态。
      def self.int_value(node : ::JSON::Any?) : Int64?
        return unless node
        if value = node.as_i64?
          return value
        end
        if text = node.as_s?
          return text.to_i64? if text.matches?(/\A-?\d+\z/)
        end
        nil
      end
    end
  end
end
