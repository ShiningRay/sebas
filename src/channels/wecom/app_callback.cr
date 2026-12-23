require "digest/sha1"
require "json"
require "../../platform/bus/bus"
require "../base"
require "../common/token_provider"
require "./crypto"
require "../../platform/store/store"

# 企微渠道（M1-WP4）：自建应用回调形态（完整落地，协议已核对）+ AIBot 长连接骨架
# （§15.1.1：AIBot 主动发消息 API 未逐页核对——开工首日核对后补主路实现）。
# 回调：验签 → 解密 → receiveid 校验 → msgid 排重（重试 3 次口径）→ 入总线，5 秒内响应。
module Sebas
  module Channels
    module Wecom
      # 出站 API typed error（M8.1-WP2 #232）：errcode 60020 = 出口 IP 不在企业
      # 可信 IP 列表——显式上报不静默；异常消息只含 errcode/errmsg 与账号 id，
      # 永不携带 secret（secret 只出现在 gettoken 的 URL 查询串，不进异常/日志）。
      class WecomApiError < ::Exception
        getter errcode : Int32

        def initialize(@errcode : Int32, message : String)
          super(message)
        end
      end

      class WecomCallbackAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.wecom")

        getter crypto : WecomCrypto
        getter health : String

        def initialize(account : ::Sebas::Platform::Config::WecomAccount, @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store)
          super("wecom", account.id)
          @account = account
          @crypto = WecomCrypto.new(
            account.credentials["token"]? || "",
            account.credentials["aes_key"]? || "",
            account.credentials["corpid"]? || ""
          )
          @health = "offline"
        end

        def credential_fingerprint : String
          Digest::SHA1.hexdigest("#{@account.credentials["corpid"]?}#{@account.credentials["aes_key"]?}")
        end

        def start : Nil
          @health = "online" # 回调形态无长连接：HTTP 面可用即可响应
        end

        def stop : Nil
          @health = "stopped"
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          # 主动发送：POST /cgi-bin/message/send（agentid 必填、touser ≤1000）；
          # access_token 走 TokenProvider（corpid + secret），token 401 由 provider 失效重取。
          provider = @token_provider
          return SendResult.error("wecom token provider not configured (account=#{@account.id})") if provider.nil?
          agentid = @account.credentials["agentid"]?.try(&.strip) || ""
          return SendResult.error("wecom agentid missing (account=#{@account.id})") if agentid.empty?
          payload = message_payload(peer, content, agentid)
          response = post_message(provider, payload, idempotency_key)
          result = handle_send_response(provider, response)
          record_event("send", result.ok?, result.ok? ? nil : "wecom message/send failed")
          result
        rescue ex : WecomApiError
          Log.error { "outbound send failed (account=#{@account.id}, errcode=#{ex.errcode}): #{ex.message}" }
          record_event("send", false, "wecom errcode=#{ex.errcode}")
          SendResult.error("wecom errcode=#{ex.errcode} (account=#{@account.id}): #{ex.message}")
        rescue ex : Common::TokenFetchError
          Log.error { "wecom gettoken failed (account=#{@account.id}): #{ex.message}" }
          record_event("send", false, "wecom gettoken failed")
          SendResult.error("wecom gettoken failed (account=#{@account.id}): #{ex.message}")
        rescue ex : ::Exception
          Log.error(exception: ex) { "outbound send error (account=#{@account.id})" }
          record_event("send", false, "wecom send failed")
          SendResult.error("wecom send failed (account=#{@account.id})")
        end

        # token 只读快照（M8.8-WP2 #847）：出站 provider 由装配点注入
        # （with_token_provider）；未注入即 not_applicable。
        def token_snapshot : Common::TokenSnapshot
          @token_provider.try(&.snapshot) || Common::TokenSnapshot.new("not_applicable", nil)
        end

        # 企微 message/send 请求体：agentid 数字按数字发、非数字原样发（真机为数字）。
        private def message_payload(peer : String, content : String, agentid : String) : String
          JSON.build do |json|
            json.object do
              json.field "touser", peer
              json.field "msgtype", "text"
              if numeric = agentid.to_i?
                json.field "agentid", numeric
              else
                json.field "agentid", agentid
              end
              json.field "text" do
                json.object { json.field "content", content }
              end
            end
          end
        end

        private def post_message(provider : Common::TokenProvider, payload : String,
                                 idempotency_key : String?) : HTTP::Client::Response
          token = provider.token.value
          base = @account.api_base_url.try(&.strip.rstrip('/')) || "https://qyapi.weixin.qq.com"
          headers = HTTP::Headers{"Content-Type" => "application/json"}
          # 幂等键透传（审计/链路追踪用途；企微接口本身无幂等参数，不承诺上游去重）
          headers["X-Idempotency-Key"] = idempotency_key if idempotency_key
          client = HTTP::Client.new(URI.parse(base))
          client.connect_timeout = 5.seconds
          client.read_timeout = 5.seconds
          begin
            client.post("/cgi-bin/message/send?access_token=#{URI.encode_www_form(token)}",
              headers: headers, body: payload)
          ensure
            client.close
          end
        end

        # 响应判定：errcode=0 取 msgid；60020（可信 IP）与 token 失效显式转 typed error。
        private def handle_send_response(provider : Common::TokenProvider,
                                         response : HTTP::Client::Response) : SendResult
          body = JSON.parse(response.body)
          errcode = body["errcode"]?.try(&.as_i?) || 0
          errmsg = body["errmsg"]?.try(&.as_s?) || response.status.to_s
          if errcode.zero? && response.success?
            return SendResult.success(body["msgid"]?.try(&.as_s?))
          end
          # token 失效：下次调用重新 gettoken（40014/42001 为企微 token 失效码）
          provider.invalidate if {40014, 42001}.includes?(errcode)
          raise WecomApiError.new(errcode, errmsg)
        rescue JSON::ParseException
          raise WecomApiError.new(response.status.value, "unparsable response (http #{response.status.value})")
        end

        def with_token_provider(provider : Common::TokenProvider) : self
          @token_provider = provider
          self
        end

        # GET URL 验证（1 秒内回显明文）；POST 消息/事件（5 秒内响应）
        def handle_callback(request : HTTP::Request) : CallbackResult
          query = request.query_params
          case request.method
          when "GET"
            verify_url(query)
          else
            receive_message(request, query)
          end
        rescue ex : CryptoError
          Log.error { "callback crypto failed (account=#{@account.id}): #{ex.message}" }
          CallbackResult.json(403, %({"error": "#{ex.message}"}))
        rescue ex : ::Exception
          Log.error(exception: ex) { "callback error (account=#{@account.id})" }
          CallbackResult.json(500, %({"error": "internal"}))
        end

        private def verify_url(query : HTTP::Params) : CallbackResult
          signature = query["msg_signature"]?
          timestamp = query["timestamp"]?
          nonce = query["nonce"]?
          echostr = query["echostr"]?
          return CallbackResult.json(400, %({"error": "missing params"})) unless signature && timestamp && nonce && echostr
          return CallbackResult.json(401, %({"error": "bad signature"})) unless @crypto.verify_signature(signature, timestamp, nonce, echostr)
          msg = @crypto.decrypt(echostr, @account.credentials["corpid"]? || "")
          CallbackResult.plain(200, msg) # 明文回显（不带引号/换行）
        end

        private def receive_message(request : HTTP::Request, query : HTTP::Params) : CallbackResult
          encrypt = extract_encrypt(request)
          return CallbackResult.json(400, %({"error": "missing encrypt"})) if encrypt.nil?
          signature = query["msg_signature"]?
          timestamp = query["timestamp"]?
          nonce = query["nonce"]?
          return CallbackResult.json(400, %({"error": "missing params"})) unless signature && timestamp && nonce
          return CallbackResult.json(401, %({"error": "bad signature"})) unless @crypto.verify_signature(signature, timestamp, nonce, encrypt)

          xml = @crypto.decrypt(encrypt, @account.credentials["corpid"]? || "")
          dispatch_inbound(parse_callback_xml(xml))
        end

        private def extract_encrypt(request : HTTP::Request) : String?
          body = request.body.try(&.gets_to_end).to_s.strip
          return if body.empty?
          if body.starts_with?('<')
            # 企微 POST 外层是 XML 密文信封：
            # <xml><ToUserName>..</ToUserName><Encrypt><![CDATA[..]]></Encrypt>..</xml>
            parse_callback_xml(body)["encrypt"]?
          else
            # 兼容既有 JSON 形态（旧 spec / 自建网关转发）
            JSON.parse(body)["encrypt"]?.try(&.as_s?)
          end
        rescue JSON::ParseException
          nil
        end

        # msgid 排重（企微重试 3 次口径）：memo 首写为准，重复投递直接 200 不重发
        private def dispatch_inbound(fields : Hash(String, String)) : CallbackResult
          msg_id = first_field?(fields, "msgid") || ""
          event_type = first_field?(fields, "event_type", "eventtype") || ""
          return CallbackResult.json(200, %({"ok": true})) if duplicate_delivery?(msg_id)
          publish_inbound(fields, msg_id, event_type)
        end

        private def first_field?(fields : Hash(String, String), *keys : String) : String?
          keys.each do |key|
            value = fields[key]?
            return value unless value.nil?
          end
          nil
        end

        private def duplicate_delivery?(msg_id : String) : Bool
          return false if msg_id.empty?
          dedup_key = "wecom:msgid:#{@account.id}:#{msg_id}"
          return true if @store.memo_get(dedup_key) == "seen"
          @store.memo_put(dedup_key, "seen")
          false
        end

        private def publish_inbound(fields : Hash(String, String), msg_id : String, event_type : String) : CallbackResult
          sender_id = first_field?(fields, "from", "fromusername") || ""
          conversation_id = first_field?(fields, "chatid", "chat_id", "conversationid", "conversation_id") || sender_id
          raw_type = first_field?(fields, "chattype", "chat_type", "conversation_type")
          conversation_type = ::Sebas::Platform::Bus::ConversationTarget.normalize_conversation_type(raw_type)
          content = first_field?(fields, "text", "content") || ""
          event_id = "wecom:#{@account.id}:#{msg_id.empty? ? "#{event_type}:#{Time.utc.to_unix_ms}" : msg_id}"
          target = ::Sebas::Platform::Bus::ConversationTarget.new(
            channel_type: "wecom",
            account_id: @account.id,
            conversation_type: conversation_type,
            conversation_id: conversation_id,
            sender_id: sender_id,
            message_id: msg_id.empty? ? nil : msg_id,
          )
          @bus.publish(target.to_inbound(event_id: event_id, content: content))
          @health = "online"
          CallbackResult.json(200, %({"ok": true}))
        end

        # 企微回调 XML 极简字段抽取；先剥外层 <xml> 包裹（否则整包被吞成一个字段）
        private def parse_callback_xml(xml : String) : Hash(String, String)
          fields = Hash(String, String).new
          stripped = xml.strip
          stripped = stripped[5..] if stripped.starts_with?("<xml>")
          stripped = stripped[0..-7] if stripped.ends_with?("</xml>")
          stripped.scan(/<(\w+)>(?:<!\[CDATA\[(.*?)\]\]>|(.*?))<\/\1>/m) do |match|
            fields[match[1].downcase] = match[2]? || match[3] || ""
          end
          fields
        end
      end
    end
  end
end
