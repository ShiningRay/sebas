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

      # 不可重连的 close code（官方 WebSocket 错误码表；4004 沿用旧口径）。
      FATAL_CLOSE_CODES = [4001, 4002, 4004, 4010, 4011, 4012, 4013, 4014, 4914, 4915]
      # 按官方建议重试 RESUME（或重新 IDENTIFY）的 close code。
      RETRYABLE_CLOSE_CODES = [4008, 4009]
      # 可重试但须清 session 后重新 IDENTIFY 的 close code：4006 无效 session、
      # 4007 seq 错；4900~4913 内部错误在判定函数里一并处理。
      IDENTIFY_REQUIRED_CLOSE_CODES = [4006, 4007]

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

        # QQ WebSocket 协议错误（异常消息不携带 token/URL）。
        class WsError < ::Exception
        end

        # Resume 被服务端 op9 Invalid Session 拒绝：上层清掉持久化 session 后
        # 下次重连改走 Identify。
        class WsSessionInvalidError < WsError
        end

        # WSS 生命周期口：连接 + Identify/Resume，返回 session_id、首条 seq 与
        # heartbeat 秒数；随后 next_dispatch 逐帧交出 op0 Dispatch（帧=JSON）。
        abstract class WsTransport
          abstract def connect_and_identify(wss_url : String, token : String,
                                            intents : Int64, session_id : String?,
                                            last_seq : Int64) : {String, Int64, Int32}
          abstract def next_dispatch : {JSON::Any, Int64}?

          # 关闭当前连接并唤醒阻塞的 next_dispatch；spec 替身可继承默认空实现。
          def close : Nil
          end

          # 最近一次断线的 WebSocket close code。
          def last_close_code : Int32?
            nil
          end

          # 服务端 op9 Invalid Session 后为 true，上层需清持久化 session。
          def session_invalidated? : Bool
            false
          end
        end

        # 真实 WSS 客户端（补 M10.2-WP5 #879 遗留的生产网络连接）：一条连接：
        # Hello(10) → Identify(2)/Resume(6) → READY/RESUMED；之后按 Hello 的
        # heartbeat_interval 发 Heartbeat(1) 并等 ACK(11)，Dispatch(0) 交上层。
        # op7 Reconnect 关闭连接并保留 session；op9 Invalid Session 在握手时抛
        # WsSessionInvalidError，连接中置 session_invalidated?。
        class HttpWsTransport < WsTransport
          HANDSHAKE_TIMEOUT    = 15.seconds
          HEARTBEAT_DEFAULT_MS =  45_000
          HEARTBEAT_MIN_MS     =     100
          HEARTBEAT_MAX_MS     = 300_000
          FRAME_CAPACITY       =     256
          Log                  = ::Sebas::Log.for("channels.qqbot.ws")

          record Handshake, session_id : String, seq : Int64, heartbeat_ms : Int32 do
            def heartbeat_seconds : Int32
              Math.max(1, (heartbeat_ms + 999) // 1000)
            end
          end

          private class Connection
            getter close_code : Int32? = nil
            getter? session_invalidated = false

            @frames = Channel({JSON::Any, Int64}).new(FRAME_CAPACITY)
            @handshake = Channel(::Exception?).new(1)
            @handshake_state = Atomic(Int32).new(0) # 0 await / 1 ok / 2 failed
            @heartbeat_stop = Channel(Nil).new(1)
            @heartbeat_ack_pending = Atomic(Bool).new(false)
            @closed = Atomic(Bool).new(false)
            @write_mutex = Mutex.new
            @heartbeat_ms = HEARTBEAT_DEFAULT_MS
            @session_id : String
            @last_seq : Int64
            @socket : ::HTTP::WebSocket? = nil

            def initialize(@url : String, @token : String, @intents : Int64,
                           resume_session : String?, @last_seq : Int64)
              @session_id = resume_session || ""
              @resuming = !resume_session.nil? && !resume_session.empty?
            end

            def start : Handshake
              socket = ::HTTP::WebSocket.new(@url)
              @socket = socket
              socket.on_message { |message| on_message(message) }
              socket.on_close { |code, _reason| finish_closed(code.value) }
              spawn(name: "sebas-qqbot-ws-reader") { read_loop(socket) }
              error = select
              when received = @handshake.receive
                received
              when timeout(HANDSHAKE_TIMEOUT)
                WsError.new("qqbot WSS 握手超时")
              end
              if error
                close
                raise error
              end
              spawn(name: "sebas-qqbot-ws-heartbeat") { heartbeat_loop }
              Handshake.new(@session_id, @last_seq, @heartbeat_ms)
            end

            def next_dispatch : {JSON::Any, Int64}?
              @frames.receive?
            end

            def close : Nil
              finish_closed
              close_socket
            end

            private def read_loop(socket : ::HTTP::WebSocket) : Nil
              socket.run
            rescue ex
              Log.debug { "qqbot ws reader stopped: #{ex.class.name}" }
            ensure
              finish_closed
            end

            private def close_socket : Nil
              socket = @socket
              socket.try(&.close)
            rescue
              nil
            end

            private def finish_closed(code : Int32? = nil) : Nil
              @close_code = code if code && @close_code.nil?
              return if @closed.swap(true)
              fail_handshake(WsError.new("qqbot WSS 连接已关闭"))
              begin
                @heartbeat_stop.close
              rescue
              end
              begin
                @frames.close
              rescue
              end
            end

            private def on_message(raw : String) : Nil
              return if @closed.get
              payload = ::JSON.parse(raw)
              if seq = payload["s"]?.try(&.as_i64?)
                @last_seq = seq if seq > @last_seq
              end
              case payload["op"]?.try(&.as_i?) || -1
              when 10 then on_hello(payload)
              when  0 then on_dispatch(payload)
              when 11 then @heartbeat_ack_pending.set(false)
              when  7 then reconnect_requested
              when  9 then invalid_session
              end
            rescue ex
              fail_handshake(WsError.new("qqbot WSS 帧处理失败：#{ex.class.name}"))
              close
            end

            private def on_hello(payload : JSON::Any) : Nil
              raw = payload.dig?("d", "heartbeat_interval").try(&.as_i64?) ||
                    HEARTBEAT_DEFAULT_MS.to_i64
              @heartbeat_ms = raw.clamp(HEARTBEAT_MIN_MS.to_i64, HEARTBEAT_MAX_MS.to_i64).to_i32
              send_frame(@resuming ? resume_json : identify_json)
            end

            private def on_dispatch(payload : JSON::Any) : Nil
              case payload["t"]?.try(&.as_s?)
              when "READY"
                on_ready(payload)
              when "RESUMED"
                on_resumed
              else
                return unless @handshake_state.get == 1
                @frames.send({payload, payload["s"]?.try(&.as_i64?) || @last_seq})
              end
            end

            private def on_ready(payload : JSON::Any) : Nil
              session_id = payload.dig?("d", "session_id").try(&.as_s?).to_s
              if session_id.empty?
                fail_handshake(WsError.new("qqbot READY 响应缺 session_id"))
                close
                return
              end
              @session_id = session_id
              succeed_handshake
            end

            private def on_resumed : Nil
              if @session_id.empty?
                fail_handshake(WsError.new("qqbot RESUMED 但无 session_id"))
                close
                return
              end
              succeed_handshake
            end

            private def succeed_handshake : Nil
              return unless @handshake_state.compare_and_set(0, 1)
              @handshake.send(nil)
            end

            private def fail_handshake(error : Exception) : Nil
              return unless @handshake_state.compare_and_set(0, 2)
              begin
                @handshake.send(error)
              rescue
                nil
              end
            end

            private def reconnect_requested : Nil
              Log.info { "qqbot WSS 服务端要求重连（op7），保留 session 待 Resume" }
              close
            end

            private def invalid_session : Nil
              @session_invalidated = true
              fail_handshake(WsSessionInvalidError.new("qqbot WSS 返回 Invalid Session（op9）"))
              close
            end

            private def heartbeat_loop : Nil
              interval = @heartbeat_ms.milliseconds
              loop do
                stopped = select
                when @heartbeat_stop.receive?
                  true
                when timeout(interval)
                  false
                end
                break if stopped || @closed.get
                if @heartbeat_ack_pending.get
                  Log.warn { "qqbot WSS heartbeat ACK 超时，重连" }
                  @close_code = 4008 if @close_code.nil?
                  finish_closed
                  close_socket
                  break
                end
                @heartbeat_ack_pending.set(true)
                begin
                  send_frame(heartbeat_json)
                rescue
                  break
                end
              end
            end

            private def send_frame(text : String) : Nil
              socket = @socket
              raise WsError.new("qqbot WSS 未连接") unless socket
              @write_mutex.synchronize { socket.send(text) }
            end

            private def identify_json : String
              JSON.build do |json|
                json.object do
                  json.field "op", 2
                  json.field "d" do
                    json.object do
                      json.field "token", "QQBot #{@token}"
                      json.field "intents", @intents
                      json.field "shard" do
                        json.array do
                          json.number 0
                          json.number 1
                        end
                      end
                      json.field "properties" do
                        json.object do
                          json.field "$os", "sebas"
                          json.field "$browser", "sebas"
                          json.field "$device", "sebas"
                        end
                      end
                    end
                  end
                end
              end
            end

            private def resume_json : String
              JSON.build do |json|
                json.object do
                  json.field "op", 6
                  json.field "d" do
                    json.object do
                      json.field "token", "QQBot #{@token}"
                      json.field "session_id", @session_id
                      json.field "seq", @last_seq
                    end
                  end
                end
              end
            end

            private def heartbeat_json : String
              JSON.build do |json|
                json.object do
                  json.field "op", 1
                  json.field "d", @last_seq
                end
              end
            end
          end

          @connection : Connection? = nil
          @connection_mutex = Mutex.new

          # allowed_hosts/allow_insecure 仅供本地回环 spec；生产构造用缺省值，
          # 仍只接受 ALLOWED_WSS_HOSTS 里的 wss 主机。
          def initialize(@allowed_hosts : Array(String) = ALLOWED_WSS_HOSTS,
                         @allow_insecure : Bool = false)
          end

          def connect_and_identify(wss_url : String, token : String,
                                   intents : Int64, session_id : String?,
                                   last_seq : Int64) : {String, Int64, Int32}
            uri = URI.parse(wss_url)
            scheme_ok = uri.scheme == "wss" || (@allow_insecure && uri.scheme == "ws")
            unless scheme_ok && @allowed_hosts.includes?(uri.host || "")
              raise WsError.new("qqbot WSS 主机不在白名单")
            end
            previous = @connection_mutex.synchronize do
              old = @connection
              @connection = nil
              old
            end
            previous.try(&.close)
            connection = Connection.new(wss_url, token, intents, session_id, last_seq)
            @connection_mutex.synchronize { @connection = connection }
            begin
              handshake = connection.start
            rescue ex
              connection.close
              raise ex
            end
            {handshake.session_id, handshake.seq, handshake.heartbeat_seconds}
          end

          def next_dispatch : {JSON::Any, Int64}?
            connection = @connection_mutex.synchronize { @connection }
            connection.try(&.next_dispatch)
          end

          def close : Nil
            connection = @connection_mutex.synchronize { @connection }
            connection.try(&.close)
          end

          def last_close_code : Int32?
            connection = @connection_mutex.synchronize { @connection }
            connection.try(&.close_code)
          end

          def session_invalidated? : Bool
            connection = @connection_mutex.synchronize { @connection }
            connection.try(&.session_invalidated?) || false
          end
        end
      end

      # peer 编码（§6.3）：c2c:<user_openid> / group:<group_openid>。
      # 官方 C2C_MESSAGE_CREATE 的 user_openid 在 author.user_openid（顶层
      # 没有）；GROUP_AT_MESSAGE_CREATE 的群标识在顶层 group_openid。
      def self.peer_for(event_type : String, payload : JSON::Any?) : String?
        return unless payload
        if event_type.includes?("GROUP")
          group_openid = payload["group_openid"]?.try(&.as_s?).presence
          return unless group_openid
          "group:#{group_openid}"
        else
          user_openid = payload.dig?("author", "user_openid").try(&.as_s?).presence ||
                        payload["user_openid"]?.try(&.as_s?).presence ||
                        payload["openid"]?.try(&.as_s?).presence
          return unless user_openid
          "c2c:#{user_openid}"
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
        timestamp = payload["timestamp"]?.try(&.as_s?) || ""
        message_id = payload["message_id"]?.try(&.as_s?).presence ||
                     payload["msg_id"]?.try(&.as_s?).presence ||
                     payload["id"]?.try(&.as_s?).presence || ""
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

      def self.close_code_requires_identify?(code : Int32) : Bool
        IDENTIFY_REQUIRED_CLOSE_CODES.includes?(code) || (4900..4913).includes?(code)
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
          @_ws_transport = ws_transport || Transport::HttpWsTransport.new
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
          begin
            session_id, _seq, _hb = ws.connect_and_identify(gateway, token,
              INTENTS_GROUP_AND_C2C, nil, 0_i64)
            !session_id.empty?
          ensure
            ws.close
          end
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
          @health = "connecting"
          spawn(name: "sebas-qqbot-gateway-" + "#" + "{@account.id}") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          @health = "stopped"
          @_ws_transport.try(&.close)
        end

        # run_loop：token → GET /gateway → 真实 WSS（Identify/Resume + 心跳由
        # transport 负责）→ next_dispatch 交给 drain。session_id/last_seq 来自
        # 持久化；断线退避 5s 重连，fatal close code 显式失败。
        private def run_loop : Nil
          while @running.get
            outcome = begin
              serve_connection
            rescue ex : Transport::WsSessionInvalidError
              @wx_sessions.session_clear(@account.id)
              @health = "degraded"
              Log.warn { "qqbot resume 被拒（Invalid Session），清 session 后重连：#{ex.message}" }
              :retry
            rescue ex
              @health = "offline"
              Log.warn { "qqbot connection failed: #{ex.message}" }
              :retry
            end
            break unless @running.get
            break if outcome == :fatal
            @sleeper.call(5)
          end
          @health = "stopped" unless @running.get
        end

        # 返回 :fatal（凭据/端点/致命 close code，不再重连）或 :retry。
        private def serve_connection : Symbol
          token = fetch_access_token
          unless token
            @health = "reauthorization_required"
            Log.error { "qqbot access_token 未取得（检查 app_id 与凭据引用）" }
            return :fatal
          end
          gateway = fetch_gateway_url(token)
          unless gateway
            @health = "reauthorization_required"
            Log.error { "qqbot gateway URL 未取得或非官方主机" }
            return :fatal
          end
          ws = @_ws_transport
          unless ws
            Log.error { "qqbot ws_transport 未注入" }
            @health = "offline"
            return :fatal
          end
          previous = @wx_sessions.session_find(@account.id)
          session_id, seq, _heartbeat_s = ws.connect_and_identify(gateway, token,
            INTENTS_GROUP_AND_C2C, previous.try(&.session_id), previous.try(&.last_seq) || 0_i64)
          @wx_sessions.session_save(@account.id, session_id, seq)
          @health = "online"
          drain(ws, session_id)
        end

        private def drain(ws : Transport::WsTransport, session_id : String) : Symbol
          while @running.get
            frame = ws.next_dispatch
            return disconnected(ws) unless frame
            payload, seq = frame
            next unless (payload["op"]?.try(&.as_i?) || -1) == 0
            @wx_sessions.session_save(@account.id, session_id, seq)
            handle_dispatch(payload)
          end
          :retry
        end

        private def disconnected(ws : Transport::WsTransport) : Symbol
          @health = "offline"
          code = ws.last_close_code
          if code && Qqbot.close_code_fatal?(code)
            @health = "degraded"
            Log.error { "qqbot gateway closed with fatal code #{code}" }
            return :fatal
          end
          if (code && Qqbot.close_code_requires_identify?(code)) || ws.session_invalidated?
            @wx_sessions.session_clear(@account.id)
          end
          :retry
        end

        # Dispatch 事件（§6.3）：C2C_MESSAGE_CREATE / GROUP_AT_MESSAGE_CREATE
        # 入库（先落库）→ 发布 Bus → 确认；重放同 event_id 由 UNIQUE 兜底。
        private def handle_dispatch(payload : JSON::Any) : Nil
          event_type = payload["t"]?.try(&.as_s?).to_s
          return unless {"C2C_MESSAGE_CREATE", "GROUP_AT_MESSAGE_CREATE"}.includes?(event_type)
          inner = payload["d"]?
          inner ||= JSON.parse(%({}))
          content = extract_text(inner)
          packet_id = payload["id"]?.try(&.as_s?).presence
          peer = Qqbot.peer_for(event_type, inner)
          return if peer.nil?
          event_id = Qqbot.event_id(@account.id, packet_id, event_type, inner, content)
          accepted = @wx_sessions.events_save(@account.id,
            [{event_id, packet_id.to_s, payload.to_json}])
          author = inner["author"]?
          sender_id = author.try(&.dig?("user_openid")).try(&.as_s?).presence ||
                      author.try(&.dig?("member_openid")).try(&.as_s?).presence ||
                      author.try(&.dig?("id")).try(&.as_s?).presence ||
                      inner["user_openid"]?.try(&.as_s?).presence
          message_id = inner["id"]?.try(&.as_s?).presence ||
                       inner["message_id"]?.try(&.as_s?).presence ||
                       inner["msg_id"]?.try(&.as_s?).presence
          accepted.each do |accepted_id|
            target = ::Sebas::Platform::Bus::ConversationTarget.new(
              channel_type: "qqbot",
              account_id: @account.id,
              conversation_type: event_type.includes?("GROUP") ? "group" : "p2p",
              conversation_id: peer,
              sender_id: sender_id,
              message_id: message_id,
            )
            inbound = target.to_inbound(event_id: accepted_id, content: content)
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
