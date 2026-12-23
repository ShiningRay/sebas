require "crypto/subtle"
require "digest/sha256"
require "http"
require "json"
require "../../platform/bus/bus"
require "../base"
require "../common/token_provider"
require "./outbound"

# 飞书/Lark 渠道（M1-WP5，design.md §5.6；渠道笔记 b1/b2/b4）：
# webhook 回调形态（完整落地）：challenge 应答 + X-Lark-Signature 验签
# （sha256(timestamp + nonce + encrypt_key + body)）+ 事件 id 排重（3 秒超时重推口径）。
# base_url 入账号配置（feishu.cn | larksuite.com，账号体系完全独立）。
# WS 长连接形态（主推）需官方 WS 协议帧细节，M1 先落 webhook + WS 骨架（协议核对后补全）。
module Sebas
  module Channels
    module Lark
      class LarkCallbackAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.lark")

        getter health : String

        def initialize(account : ::Sebas::Platform::Config::LarkAccount, @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store)
          super("lark", account.id)
          @account = account
          @health = "offline"
          @outbound = nil.as(LarkOutbound?)
        end

        def credential_fingerprint : String
          ::Digest::SHA256.hexdigest("#{@account.platform}#{@account.credentials["app_id"]?}#{@account.credentials["app_secret"]?}")
        end

        def start : Nil
          @health = "online" # webhook 形态无长连接
        end

        def stop : Nil
          @health = "stopped"
        end

        # 出站（M8.1-WP4 #234）：与 WS 形态共用 `LarkOutbound`；未注入即 typed error。
        def with_outbound(outbound : LarkOutbound) : Nil
          @outbound = outbound
        end

        # 只读内省（M8.8-WP2 #847，accounts.status）：透传出站 token/限流快照；
        # 未注入出站时 token 报 not_applicable（无刷新流）、限流为 nil。
        def token_snapshot : Common::TokenSnapshot
          @outbound.try(&.token_provider).try(&.snapshot) ||
            Common::TokenSnapshot.new("not_applicable", nil)
        end

        def rate_limit_snapshot : Common::LimitSnapshot?
          @outbound.try(&.limiter.snapshot(@account_id))
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          outbound = @outbound
          return SendResult.error("lark outbound not configured (account=#{@account.id})") if outbound.nil?
          outbound.send(@account.id, peer, content)
        end

        # URL 校验挑战 + 事件接收（3 秒内响应口径：验签+落库+入总线即返回）
        def handle_callback(request : HTTP::Request) : CallbackResult
          body = request.body.try(&.gets_to_end) || ""
          return CallbackResult.json(400, %({"error": "empty body"})) if body.empty?

          unless verify_signature(request, body)
            return CallbackResult.json(401, %({"error": "bad signature"}))
          end

          payload = JSON.parse(body)
          # URL 校验挑战（type: url_verification）
          if payload["type"]?.try(&.as_s?) == "url_verification"
            challenge = payload["challenge"]?.try(&.as_s?) || ""
            return CallbackResult.json(200, {challenge: challenge}.to_json)
          end

          dispatch_event(payload)
          CallbackResult.json(200, %({"ok": true}))
        rescue ex : ::Exception
          Log.error(exception: ex) { "lark callback error (account=#{@account.id})" }
          CallbackResult.json(500, %({"error": "internal"}))
        end

        # 推荐签名：sha256(timestamp + nonce + encrypt_key + body) vs X-Lark-Signature
        private def verify_signature(request : HTTP::Request, body : String) : Bool
          encrypt_key = @account.credentials["encrypt_key"]?
          return true unless encrypt_key # 未配 Encrypt Key 时不做签名校验（官方自评低安全，文档化取舍）

          timestamp = request.headers["X-Lark-Request-Timestamp"]?
          nonce = request.headers["X-Lark-Request-Nonce"]?
          signature = request.headers["X-Lark-Signature"]?
          return false unless timestamp && nonce && signature
          expected = ::Digest::SHA256.hexdigest(timestamp + nonce + encrypt_key + body)
          ::Crypto::Subtle.constant_time_compare(expected, signature)
        end

        # 事件 id 排重（超时重推口径）：memo 首写为准；入总线即回 200（3 秒约束）
        private def dispatch_event(payload : JSON::Any) : Nil
          event_id = payload.dig?("header", "event_id").try(&.as_s?) || ""
          unless event_id.empty?
            dedup_key = "lark:event:#{@account.id}:#{event_id}"
            return if @store.memo_get(dedup_key) == "seen" # 重复事件 id 不二投
            @store.memo_put(dedup_key, "seen")
          end

          sender_id = payload.dig?("event", "sender", "sender_id", "open_id").try(&.as_s?) || ""
          content = payload.dig?("event", "message", "content").try(&.as_s?) || ""
          event_type = payload.dig?("header", "event_type").try(&.as_s?) || ""
          raw_chat_type = payload.dig?("event", "message", "chat_type").try(&.as_s?)
          conversation_type = ::Sebas::Platform::Bus::ConversationTarget.normalize_conversation_type(raw_chat_type)
          chat_id = payload.dig?("event", "message", "chat_id").try(&.as_s?) || ""
          # 私聊沿用 ou_<open_id> 键；群聊目的地必须是平台给出的 chat_id，
          # 缺失时不能拿发送者冒充群目标。
          conversation_id = case conversation_type
                            when "p2p"   then sender_id
                            when "group" then chat_id
                            else              chat_id
                            end
          return if conversation_id.empty?
          message_id = payload.dig?("event", "message", "message_id").try(&.as_s?)
          target = ::Sebas::Platform::Bus::ConversationTarget.new(
            channel_type: "lark",
            account_id: @account.id,
            conversation_type: conversation_type,
            conversation_id: conversation_id,
            sender_id: sender_id,
            message_id: message_id,
          )
          @bus.publish(target.to_inbound(
            event_id: "lark:#{@account.id}:#{event_id.empty? ? "#{event_type}:#{Time.utc.to_unix_ms}" : event_id}",
            content: content,
          ))
          @health = "online"
        end
      end
    end
  end
end
