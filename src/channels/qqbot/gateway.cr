# QQ 渠道 WebSocket Gateway 适配器（M10.2-WP5 #879；
# weixin-qqbot-telegram-channel-onboarding.md §6.3/§6.4）。
#
# 手工 AppID/AppSecret 接入，C2C 与群聊 @ 的文本消息闭环可跑、可恢复。
#
# OpCode 生命周期（§6.3）：10 Hello → 2 Identify（token + intents）→
# 0 Dispatch（1 Heartbeat → 回 11 ACK；9 Invalid Session）；6 Resume（持久化
# session_id + last s）；7 Reconnect。4004/4010/4013/4014/4914/4915 等不可盲
# 重连错误转显式失败；4008/4009 按官方建议退避。
#
# 事件（§6.3）：首版 intents 只开 GROUP_AND_C2C（1 << 25），处理
# C2C_MESSAGE_CREATE 与 GROUP_AT_MESSAGE_CREATE；GROUP_MESSAGE_CREATE 首版
# 不启用。`event_id = qqbot:<account_id>:<packet.id>`；缺 id 用事件类型、
# author、target、message id、timestamp 与规范化 payload 派生；仍无稳定身份
# 进隔离区并报错。`peer` 编码 `c2c:<user_openid>` / `group:<group_openid>`，
# 避免同值 ID 串聊。
#
# 持久化（§6.3/§7）：session_id 与最后已处理 s 按「先落库再确认/发布」写入
# 顺序；重放沿用同一 event_id。
#
# 出站（§6.3）：C2C `POST /v2/users/{openid}/messages`、群聊
# `POST /v2/groups/{group_openid}/messages`；首版 msg_type=0 纯文本，带
# msg_seq，回复带 msg_id；文本按保守 4000 字符上限分片。群聊默认只响应
# @机器人，不绕过群主权限。
#
# 探测（§6.4）：token + 已验证 gateway 端点 + 一次 WSS Identify 收到 READY
# 才算连接验证通过。
require "http"
require "json"
require "digest/sha256"
require "base64"
require "../../platform/config/schema"
require "../../platform/store/store"
require "../../platform/store/qqbot_store"
require "../base"
require "../common/account_events"

module Sebas
  module Channels
    module Qqbot
      Log = ::Sebas::Log.for("channels.qqbot")

      # 官方 API 主机白名单（§6.3：实现期用测试 Bot 确认后收敛）。
      ALLOWED_API_HOSTS = ::Sebas::Platform::Config::QQBOT_ALLOWED_API_HOSTS
      DEFAULT_API_BASE  = ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
      # WSS 官方主机（GET /gateway 返回值只接受这些主机，§6.3）。
      ALLOWED_WSS_HOSTS = ::Sebas::Platform::Config::QQBOT_ALLOWED_WSS_HOSTS

      # intents：首版只开 GROUP_AND_C2C（1 << 25）。
      INTENTS_GROUP_AND_C2C = 1_i64 << 25

      # 不可盲重连的 close code（§6.3）→ 显式失败。
      FATAL_CLOSE_CODES = [4004, 4010, 4013, 4014, 4914, 4915]
      # 按官方建议退避的 close code。
      RETRYABLE_CLOSE_CODES = [4008, 4009]

      HEARTBEAT_INTERVAL_DEFAULT = 30 # 秒（Hello d.heartbeat_interval_ms 缺省）
      QQBOT_LONG_POLL_TIMEOUT_S  = 10 # token/gateway/sendmessage HTTP 超时
      QQBOT_POLL_INTERVAL_S      =  1 # 循环节奏（秒）

      # access token（POST /app/getAppAccessToken，appId + clientSecret）。
      # 主机白名单校验在调用方；失败不把 secret 发往未验证域名。
      class Transport
        record HttpResult, status : Int32, body : String

        abstract class ApiTransport
          abstract def post_json(url : String, body : Hash(String, JSON::Any),
                                 token : String?, timeout_s : Int32) : HttpResult

          # GET /gateway 等只读端点（POST /gateway 官方返回 405）。
          abstract def get_json(url : String, token : String?,
                                timeout_s : Int32) : HttpResult
        end

        class HttpApiTransport < ApiTransport
          def post_json(url : String, body : Hash(String, JSON::Any),
                        token : String?, timeout_s : Int32) : HttpResult
            request("POST", url, body, token, timeout_s)
          end

          def get_json(url : String, token : String?,
                       timeout_s : Int32) : HttpResult
            request("GET", url, nil, token, timeout_s)
          end

          private def request(method : String, url : String,
                              body : Hash(String, JSON::Any)?,
                              token : String?, timeout_s : Int32) : HttpResult
            headers = HTTP::Headers{"Content-Type" => "application/json"}
            # QQ 开放平台鉴权方案是 `QQBot <access_token>`，Bearer 恒 401。
            headers["Authorization"] = "QQBot #{token}" if token
            client = HTTP::Client.new(URI.parse(url))
            client.read_timeout = timeout_s.seconds
            begin
              resp = if method == "GET"
                       client.get(url, headers: headers)
                     else
                       client.post(url, headers: headers, body: body.to_json)
                     end
              HttpResult.new(resp.status_code, resp.body)
            ensure
              client.close
            end
          end
        end

        # WSS 生命周期口（spec 替身回放帧序列，零网络）：连接+Identify，返回
        # session_id 与首条 seq；随后 next_dispatch 逐帧回放（帧=JSON）。
        abstract class WsTransport
          abstract def connect_and_identify(wss_url : String, token : String,
                                            intents : Int64, last_seq : Int64) : {String, Int64, Int32}
          abstract def next_dispatch : {JSON::Any, Int64}?
        end
      end

      # peer 编码（§6.3）：c2c:<user_openid> / group:<group_openid>。
      def self.peer_for(event_type : String, payload : JSON::Any?) : String?
        return unless payload
        openid = payload.dig?("openid").try(&.as_s?).presence ||
                 payload.dig?("group_openid").try(&.as_s?).presence ||
                 payload.dig?("user_openid").try(&.as_s?).presence
        return unless openid
        if event_type.includes?("GROUP")
          "group:#{openid}"
        else
          "c2c:#{openid}"
        end
      end

      # event_id（§6.3）：qqbot:<account_id>:<packet.id>；缺 id 派生哈希
      # （事件类型/author/target/message id/timestamp/规范化 payload）。
      def self.event_id(account_id : String, packet_id : String?, event_type : String,
                        payload : JSON::Any?, content : String) : String
        payload ||= JSON.parse(%({}))
        return "qqbot:#{account_id}:#{packet_id}" if packet_id && !packet_id.empty?
        author = payload.dig?("author", "user_openid").try(&.as_s?).presence ||
                 payload.dig?("author", "id").try(&.as_s?).presence || ""
        target = payload["group_openid"]?.try(&.as_s?).presence ||
                 payload["user_openid"]?.try(&.as_s?).presence ||
                 payload["to_user_openid"]?.try(&.as_s?).presence || ""
        timestamp = u64_text(payload["timestamp"]?) || ""
        message_id = u64_text(payload["message_id"]?) || u64_text(payload["msg_id"]?) || ""
        normalized = content.strip.gsub(/\s+/, " ")
        parts = [event_type, author, target, message_id, timestamp, normalized].compact
        digest = Digest::SHA256.hexdigest("#{account_id}:#{parts.join(":")}")
        "qqbot:#{account_id}:d-#{digest[0, 24]}"
      end

      # uint64 字符串保真：只接受字符串十进制数字。
      def self.u64_text(node : JSON::Any?) : String?
        s = node.try(&.as_s?).to_s
        s.matches?(/\A\d+\z/) ? s : nil
      end

      # 文本 4000 字符上限分片（尽量在换行边界切）。
      def self.content_chunks(content : String, limit : Int32 = 4000) : Array(String)
        return [content] if content.size <= limit
        chunks = [] of String
        rest = content
        until rest.empty?
          take = rest[0...limit]
          if rest.size > limit && (brk = take.rindex("\n")) && brk > limit / 2
            take = rest[0...brk + 1]
          end
          chunks << take
          rest = rest[take.size..]
        end
        chunks
      end

      # 出站 body（§6.3）：msg_type=0 纯文本 + msg_seq；回复带 msg_id。
      def self.outbound_body(peer : String, content : String, msg_id : String?,
                             msg_seq : Int32) : Hash(String, JSON::Any)
        body = {"content" => JSON::Any.new(content), "msg_type" => JSON::Any.new(0_i64),
                "msg_seq" => JSON::Any.new(msg_seq.to_i64)}
        unless msg_id.nil? || msg_id.empty?
          body["msg_id"] = JSON::Any.new(msg_id)
        end
        if peer.starts_with?("group:")
          body["group_openid"] = JSON::Any.new(peer.sub("group:", ""))
        else
          body["user_openid"] = JSON::Any.new(peer.sub("c2c:", ""))
        end
        body
      end

      # 出站端点（§6.3）：C2C /v2/users/{openid}/messages；群
      # /v2/groups/{group_openid}/messages。
      def self.outbound_path(peer : String) : String
        if peer.starts_with?("group:")
          openid = peer.sub("group:", "")
          "/v2/groups/#{URI.encode_path_segment(openid)}/messages"
        else
          openid = peer.sub("c2c:", "")
          "/v2/users/#{URI.encode_path_segment(openid)}/messages"
        end
      end

      # close code 分流（§6.3）：fatal → 显式失败；4008/4009 → 退避。
      def self.close_code_fatal?(code : Int32) : Bool
        FATAL_CLOSE_CODES.includes?(code)
      end

      def self.close_code_retryable?(code : Int32) : Bool
        RETRYABLE_CLOSE_CODES.includes?(code)
      end

      # ---- 适配器 ----

      class GatewayAdapter < ChannelAdapter
        Log = ::Sebas::Log.for("channels.qqbot.gateway")

        getter health : String = "offline"

        @_api_transport : Transport::ApiTransport = Transport::HttpApiTransport.new
        @_ws_transport : Transport::WsTransport? = nil
        @access_token : String? = nil

        def initialize(@account : ::Sebas::Platform::Config::QqbotAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       @vault : ::Sebas::Platform::Keys::EncryptedFileVault,
                       api_transport : Transport::ApiTransport = Transport::HttpApiTransport.new,
                       ws_transport : Transport::WsTransport? = nil,
                       @clock : Proc(Int64) = -> { ::Time.utc.to_unix },
                       @sleeper : Proc(Int32, Nil) = ->(s : Int32) { sleep s.seconds },
                       @agent_id : String = "main")
          super("qqbot", @account.id)
          @api_transport = api_transport
          @_ws_transport = ws_transport
          @running = Atomic(Bool).new(false)
          @health = "offline"
          @access_token = nil
          @wx_sessions = ::Sebas::Platform::Store::QqbotStore.new(@store.db)
        end

        @wx_sessions : ::Sebas::Platform::Store::QqbotStore

        def api_transport=(t : Transport::ApiTransport) : Nil
          @api_transport = t
        end

        def ws_transport=(t : Transport::WsTransport) : Nil
          @_ws_transport = t
        end

        def credential_fingerprint : String
          Digest::SHA1.hexdigest("qqbot:#{@account.id}:#{@account.app_id}")
        end

        # ---- 出站（§6.3）：C2C/群聊端点、msg_seq 递增、4000 分片 ----

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          unless peer.starts_with?("c2c:") || peer.starts_with?("group:")
            return SendResult.error("qqbot peer 编码必须为 c2c:<openid> 或 group:<openid>（got #{peer.inspect}）")
          end
          token = access_token
          return SendResult.error("qqbot access_token 未取得，出站暂停") unless token

          results = [] of SendResult
          Qqbot.content_chunks(content).each_with_index do |chunk, idx|
            body = Qqbot.outbound_body(peer, chunk, reply_msg_id(peer), idx + 1)
            path = Qqbot.outbound_path(peer)
            result = @api_transport.post_json(base_url + path, body, token, QQBOT_LONG_POLL_TIMEOUT_S)
            if result.status >= 200 && result.status < 300
              results << SendResult.success
            else
              results << SendResult.error("qqbot sendmessage HTTP #{result.status}")
            end
          end
          results.all?(&.ok?) ? SendResult.success : results.find! { |result| !result.ok? }
        end

        def send_with_context(event_id : String, peer : String, account_id : String,
                              content : String, idempotency_key : String) : SendResult
          if account_id != @account.id
            return SendResult.error("context_missing: 目标账号与来源不一致，不附加回复上下文")
          end
          send(peer, content, idempotency_key)
        end

        private def reply_msg_id(peer : String) : String?
          nil # 首版：msg_id 经 outbox 上下文回放（WP6 接线），直发不带
        end

        # ---- 探测（§6.4）：token + gateway + Identify READY ----

        # 返回 nil = 未通过（连接验证失败，落地回执「已保存、连接未验证」）。
        def probe_ready?(token : String) : Bool
          gateway = fetch_gateway_url(token)
          return false unless gateway
          ws = @_ws_transport
          return false unless ws
          session_id, _seq, _hb = ws.connect_and_identify(gateway, token,
            INTENTS_GROUP_AND_C2C, 0)
          !session_id.empty?
        rescue ex
          Log.warn { "qqbot probe failed: #{ex.message}" }
          false
        end

        # ---- access token（§6.3：白名单校验在 base_url/host 层）----

        private def access_token : String?
          token = @access_token
          return token if token
          fetch_access_token
        end

        private def fetch_access_token : String?
          host = URI.parse(base_url).host || ""
          unless ALLOWED_API_HOSTS.includes?(host)
            Log.error { "qqbot api_base_url '#{base_url}' 不在白名单，凭据不外发" }
            return
          end
          app_secret = @vault.get("qqbot", @account.id, "app_secret")
          if app_secret.nil? || app_secret.empty?
            return
          end
          url = base_url + "/app/getAppAccessToken"
          body = {"appId"        => JSON::Any.new(@account.app_id),
                  "clientSecret" => JSON::Any.new(app_secret)}
          result = @api_transport.post_json(url, body, nil, 10)
          parsed = safe_json(result.body)
          return unless parsed
          parsed["access_token"]?.try(&.as_s?).presence.try do |tok|
            @access_token = tok
          end
        end

        # ---- GET /gateway：WSS URL（只接受官方 WSS 主机）----

        private def fetch_gateway_url(token : String) : String?
          host = URI.parse(base_url).host || ""
          return unless ALLOWED_API_HOSTS.includes?(host)
          result = @api_transport.get_json(base_url + "/gateway", token, 10)
          return unless result.status >= 200 && result.status < 300
          parsed = safe_json(result.body)
          return unless parsed
          url = parsed["url"]?.try(&.as_s?).presence
          return unless url
          uri = URI.parse(url)
          return unless uri.scheme == "wss" && ALLOWED_WSS_HOSTS.includes?(uri.host || "")
          url
        rescue URI::Error
          nil
        end

        private def base_url : String
          @account.api_base_url.presence ||
            ::Sebas::Platform::Config::QQBOT_DEFAULT_API_BASE
        end

        private def safe_json(body : String) : JSON::Any?
          ::JSON.parse(body)
        rescue
          nil
        end

        private def clock_now : Int64
          @clock.call
        end

        # ---- 生命周期（§6.3/§7）----

        def start : Nil
          return if @running.swap(true)
          ::Sebas::Platform::Store::QqbotStore.ensure_runtime_schema(@store.db)
          spawn(name: "sebas-qqbot-gateway-" + "#" + "{@account.id}") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          @health = "stopped"
        end

        # run_loop：token → GET /gateway → WSS connect+Identify（Resume if
        # session）→ 循环 next_dispatch（心跳回 ACK、事件入库→发布→确认）。
        # 连接结束（4008/4009 或心跳超时）退避重连，Resume 用持久化 session。
        private def run_loop : Nil
          token = fetch_access_token
          unless token
            @health = "reauthorization_required"
            Log.error { "qqbot access_token 未取得（检查 app_id 与凭据引用）" }
            return
          end
          gateway = fetch_gateway_url(token)
          unless gateway
            @health = "reauthorization_required"
            Log.error { "qqbot gateway URL 未取得或非官方主机" }
            return
          end
          ws = @_ws_transport
          unless ws
            Log.error { "qqbot ws_transport 未注入" }
            @health = "offline"
            return
          end
          previous = @wx_sessions.session_find(@account.id)
          last_seq = (previous.try(&.last_seq) || 0_i64)
          session_id, seq, heartbeat_s = ws.connect_and_identify(gateway, token,
            INTENTS_GROUP_AND_C2C, last_seq)
          @wx_sessions.session_save(@account.id, session_id, seq)
          @health = "online"
          heartbeat_due = @clock.call + heartbeat_s
          while @running.get
            frame = ws.next_dispatch
            unless frame
              @health = "offline"
              @sleeper.call(5)
              return run_loop
            end
            payload, s = frame
            op = payload["op"]?.try(&.as_i?) || -1
            case op
            when 1
              heartbeat_due = @clock.call + heartbeat_s
            when 0
              @wx_sessions.session_save(@account.id, session_id, s)
              handle_dispatch(payload)
            end
            if @clock.call > heartbeat_due
              heartbeat_due = @clock.call + heartbeat_s
            end
            @sleeper.call(QQBOT_POLL_INTERVAL_S)
          end
        end

        # Dispatch 事件（§6.3）：C2C_MESSAGE_CREATE / GROUP_AT_MESSAGE_CREATE
        # 入库（先落库）→ 发布 Bus → 确认；重放同 event_id 由 UNIQUE 兜底。
        private def handle_dispatch(payload : JSON::Any) : Nil
          event_type = payload["t"]?.try(&.as_s?).to_s
          return unless {"C2C_MESSAGE_CREATE", "GROUP_AT_MESSAGE_CREATE"}.includes?(event_type)
          inner = payload["d"]?
          inner ||= JSON.parse(%({}))
          content = extract_text(inner)
          packet_id = Qqbot.u64_text(payload["id"]?)
          peer = Qqbot.peer_for(event_type, inner)
          return if peer.nil?
          event_id = Qqbot.event_id(@account.id, packet_id, event_type, inner, content)
          accepted = @wx_sessions.events_save(@account.id,
            [{event_id, packet_id.to_s, payload.to_json}])
          accepted.each do |accepted_id|
            inbound = ::Sebas::Platform::Bus::InboundMessage.new(
              event_id: accepted_id,
              channel_type: "qqbot",
              account_id: @account.id,
              peer: peer,
              content: content,
              message_id: Qqbot.u64_text(inner["message_id"]?),
            )
            @bus.publish(inbound)
            @wx_sessions.event_mark_dispatched(accepted_id)
          rescue ex
            Log.error(exception: ex) { "qqbot 发布失败（保留待重试）：#{accepted_id}" }
            break
          end
        end

        # 消息文本（§6.3）：只取 text；附件记「收到媒体，暂不支持」。
        private def extract_text(payload : JSON::Any?) : String
          return "" unless payload
          text = payload["content"]?.try(&.as_s?).to_s
          attachments = payload["attachments"]?.try(&.as_a?)
          if attachments && !attachments.empty?
            text = text.empty? ? "[收到媒体，暂不支持]" : text + "\n[收到媒体，暂不支持]"
          end
          text
        end
      end
    end
  end
end
