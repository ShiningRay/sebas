# 钉钉 Stream 长连接运行时（M10.3-WP2 #888；契约 §6、§8）。
#
# 每账号一条受监督 fiber；每次建连先 POST connections/open 取新 endpoint 与
# 一次性 ticket，endpoint 只接受官方 WSS 主机。写入顺序：
#   CALLBACK 归一 → 落 inbox（dispatched=0，webhook 加密）→ 提交 →
#   按帧 headers.messageId ACK → 发布 Bus → 置 dispatched=1。
# 启动/重连时先扫描未投递行（连接成功后补投）；disconnect 或断线后退避并
# 重新取 ticket。ACK/重放使用同一 event_id，平台 fire-and-forget 不依赖重推。
require "digest/sha256"
require "json"
require "../../platform/bus/bus"
require "../../platform/config/schema"
require "../../platform/store/store"
require "../../platform/store/dingtalk_store"
require "../base"
require "./dingtalk"
require "./transport"

module Sebas
  module Channels
    module Dingtalk
      class StreamAdapter < ChannelAdapter
        Log = ::Sebas::Log.for("channels.dingtalk.stream")

        OPEN_TIMEOUT_S = 10
        getter health : String = "offline"

        @dingtalk_store : ::Sebas::Platform::Store::DingtalkStore
        @api_transport : ApiTransport
        @ws_connector : WsConnector
        @token_provider : Common::TokenProvider?
        @session : WsSession?
        @session_mutex = Mutex.new
        @stopped : Channel(Nil)?
        @running = Atomic(Bool).new(false)

        def initialize(@account : ::Sebas::Platform::Config::DingtalkAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       @vault : ::Sebas::Platform::Keys::EncryptedFileVault,
                       api_transport : ApiTransport = HttpApiTransport.new,
                       ws_connector : WsConnector = HttpWsConnector.new,
                       token_provider : Common::TokenProvider? = nil,
                       @initial_backoff_s : Int32 = 1,
                       @max_backoff_s : Int32 = 60,
                       @stop_timeout : ::Time::Span = 5.seconds,
                       @sleeper : Proc(Int32, Nil) = ->(seconds : Int32) { sleep seconds.seconds })
          super(CHANNEL_TYPE, @account.id)
          @api_transport = api_transport
          @ws_connector = ws_connector
          @token_provider = token_provider
          @dingtalk_store = ::Sebas::Platform::Store::DingtalkStore.new(@store.db)
        end

        # 同 client_id 只允许一条连接（Supervisor 按指纹 park 第二个实例）。
        def credential_fingerprint : String
          Digest::SHA256.hexdigest("dingtalk:#{@account.client_id}")
        end

        def token_snapshot : Common::TokenSnapshot
          @token_provider.try(&.snapshot) || Common::TokenSnapshot.new("unknown", nil)
        end

        # 出站属于 M10.3-WP3；WP2 不提供半套发送，明确报不支持。
        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          SendResult.error("dingtalk outbound not configured (M10.3-WP3)")
        end

        # ---- start/stop 幂等；单 fiber 逐帧同步处理，stop 关闭连接以停止接收，
        # 已有 in-flight 回调在 stop 等待窗口内完成落库/ACK/发布。 ----

        def start : Nil
          return if @running.swap(true)
          begin
            @dingtalk_store.ensure_runtime_schema
          rescue ex
            @running.set(false)
            raise ex
          end
          @stopped = Channel(Nil).new(1)
          @health = "connecting"
          spawn(name: "sebas-dingtalk-stream-#{@account.id}") { run_loop }
        end

        def stop : Nil
          return unless @running.get
          @running.set(false)
          close_session
          if stopped = @stopped
            select
            when stopped.receive
            when timeout(@stop_timeout)
              Log.warn { "dingtalk stop drain timeout (account=#{@account.id})" }
            end
          end
          @health = "stopped"
        end

        # 退避序列：1s 起、封顶 60s（可注入，spec 用假 sleeper 记录）。
        def self.next_backoff(current : Int32, max : Int32) : Int32
          Math.min(current * 2, max)
        end

        private def next_backoff(current : Int32) : Int32
          self.class.next_backoff(current, @max_backoff_s)
        end

        private def run_loop : Nil
          delay = @initial_backoff_s
          while @running.get
            connected = false
            begin
              connected = connect_and_serve
            rescue MissingCredentialError
              @health = "reauthorization_required"
              Log.warn { "dingtalk stream credentials missing (account=#{@account.id})" }
              break
            rescue ex : Exception
              @health = "offline"
              # 绝不记录 ex.message：可能含带一次性 ticket 的 URL 或上游细节。
              Log.warn { "dingtalk stream attempt failed (account=#{@account.id}): #{ex.class.name}" }
            ensure
              close_session
            end
            break unless @running.get
            delay = @initial_backoff_s if connected
            @sleeper.call(delay)
            delay = next_backoff(delay)
          end
        ensure
          @running.set(false)
          begin
            @stopped.try(&.send(nil))
          rescue
            nil
          end
        end

        # 返回 true 表示本连接曾成功建立（用于重置退避）；连接前失败抛异常。
        private def connect_and_serve : Bool
          @health = "connecting"
          provider = ensure_token_provider
          raise MissingCredentialError.new("dingtalk client_secret missing") unless provider
          # token 刷新失败抛 TokenFetchError → 外层按瞬时失败退避重试；快照只在
          # 实际 fetch 后变化，状态查询本身绝不触发网络。
          provider.token
          pending = @dingtalk_store.incoming_unpublished(@account.id)
          info = open_connection
          url = Dingtalk.wss_url(info.endpoint, info.ticket)
          session = @ws_connector.connect(url)
          @session_mutex.synchronize { @session = session }
          @health = "online"
          replay_rows(pending)
          serve(session)
          true
        ensure
          close_session
        end

        private def serve(session : WsSession) : Nil
          while @running.get
            raw = session.receive
            break if raw.nil?
            keep = handle_frame(raw, session)
            break unless keep
            replay_unpublished
          end
        end

        private def handle_frame(raw : String, session : WsSession) : Bool
          parsed = JSON.parse(raw)
          frame = parsed.as_h?
          return true unless frame
          type = Dingtalk.string_value(frame["type"]?)
          headers = frame["headers"]?.try(&.as_h?) || {} of String => ::JSON::Any
          message_id = Dingtalk.string_value(headers["messageId"]?)
          topic = Dingtalk.string_value(headers["topic"]?)
          data = parse_frame_data(frame["data"]?)
          case type
          when "SYSTEM"
            handle_system(topic, data, message_id, session)
          when "CALLBACK"
            handle_callback(data, message_id, session) if topic == BOT_TOPIC
            true
          else
            true
          end
        rescue ::JSON::ParseException
          Log.warn { "dingtalk frame invalid (account=#{@account.id})" }
          true
        rescue ex : Exception
          Log.warn { "dingtalk frame handling failed (account=#{@account.id}): #{ex.class.name}" }
          true
        end

        # SYSTEM ping 回 opaque；disconnect 返回 false 让会话结束并由外层重新取
        # ticket 建连。其它 SYSTEM 帧忽略。
        private def handle_system(topic : String, data : ::JSON::Any?,
                                  message_id : String, session : WsSession) : Bool
          case topic
          when "ping"
            opaque = data.try(&.["opaque"]?)
            send_ack(session, Dingtalk.ping_ack(message_id, opaque))
            true
          when "disconnect"
            false
          else
            true
          end
        end

        private def handle_callback(data : ::JSON::Any?, message_id : String,
                                    session : WsSession) : Nil
          return unless data
          normalized = Dingtalk.normalize_inbound(@account.id, data)
          return unless normalized

          entry = ::Sebas::Platform::Store::DingtalkIncoming.new(
            account_id: @account.id,
            event_id: normalized.event_id,
            msg_id: normalized.msg_id,
            peer: normalized.peer,
            chat_type: normalized.chat_type,
            conversation_id: normalized.conversation_id,
            conversation_type: normalized.conversation_type,
            sender_staff_id: normalized.sender_staff_id,
            sender_corp_id: normalized.sender_corp_id,
            sender_nick: normalized.sender_nick,
            robot_code: normalized.robot_code,
            content: normalized.content,
            raw: normalized.raw,
            session_webhook: normalized.session_webhook,
            session_webhook_expired_time: normalized.session_webhook_expired_time,
          )
          inserted = @dingtalk_store.incoming_save(entry, @vault)
          # 只有落库事务提交（或确认已有同一行）之后才允许 ACK。
          send_ack(session, Dingtalk.callback_ack(message_id)) unless message_id.empty?
          publish_normalized(normalized) if inserted
        end

        private def parse_frame_data(node : ::JSON::Any?) : ::JSON::Any?
          return unless node
          if text = node.as_s?
            parsed = JSON.parse(text)
            return parsed.as_h? ? parsed : nil
          end
          node.as_h? ? node : nil
        rescue ::JSON::ParseException
          nil
        end

        private def send_ack(session : WsSession, frame : String) : Nil
          session.send(frame)
        rescue ex : Exception
          # ACK 发送失败不阻止已落库消息发布；连接由外层重连/补投。
          Log.warn { "dingtalk ack send failed (account=#{@account.id}): #{ex.class.name}" }
        end

        private def publish_normalized(normalized : NormalizedInbound) : Nil
          inbound = ::Sebas::Platform::Bus::InboundMessage.new(
            event_id: normalized.event_id,
            channel_type: CHANNEL_TYPE,
            account_id: @account.id,
            peer: normalized.peer,
            content: normalized.content,
            message_id: normalized.msg_id,
            source: ::Sebas::Platform::Bus::SourceContext.new(
              chat_type: normalized.chat_type,
              sender: normalized.sender_staff_id,
            ),
          )
          @bus.publish(inbound)
          @dingtalk_store.incoming_mark_dispatched(normalized.event_id)
        end

        private def replay_unpublished : Nil
          replay_rows(@dingtalk_store.incoming_unpublished(@account.id))
        end

        # 同一 event_id 重放；发布后确认置 1。任一行失败保留 dispatched=0，
        # 停止本轮避免越过队首乱序，等下次连接/帧循环再试。
        private def replay_rows(rows : Array(::Sebas::Platform::Store::DingtalkInboxRow)) : Nil
          rows.each do |row|
            break unless @running.get
            begin
              parsed = JSON.parse(row.raw)
              normalized = Dingtalk.normalize_inbound(@account.id, parsed)
              next unless normalized
              publish_normalized(normalized)
            rescue ex : Exception
              Log.warn { "dingtalk replay failed (account=#{@account.id}, event=#{row.event_id}): #{ex.class.name}" }
              break
            end
          end
        end

        # ---- 凭据 / token / 建连 ----

        private def client_secret : String?
          @vault.get("dingtalk", @account.id, "client_secret").presence
        end

        private def ensure_token_provider : Common::TokenProvider?
          return @token_provider if @token_provider
          secret = client_secret
          return unless secret
          provider = Common::DingtalkTokenProvider.new(@account.client_id, secret)
          provider.observes("dingtalk", @account.id)
          @token_provider = provider
        end

        private def open_connection : ConnectionInfo
          secret = client_secret
          raise MissingCredentialError.new("dingtalk client_secret missing") unless secret
          subscriptions = [
            ::JSON::Any.new({"topic" => ::JSON::Any.new(BOT_TOPIC),
                             "type"  => ::JSON::Any.new("CALLBACK")}),
          ]
          body = {
            "clientId"      => ::JSON::Any.new(@account.client_id),
            "clientSecret"  => ::JSON::Any.new(secret),
            "subscriptions" => ::JSON::Any.new(subscriptions),
          }
          result = @api_transport.post_json(API_BASE + OPEN_PATH, body, OPEN_TIMEOUT_S)
          unless result.status >= 200 && result.status < 300
            raise StreamOpenError.new("dingtalk connections/open http #{result.status}")
          end
          parsed = begin
            JSON.parse(result.body)
          rescue ::JSON::ParseException
            raise StreamOpenError.new("dingtalk connections/open response invalid JSON")
          end
          hash = parsed.as_h?
          raise StreamOpenError.new("dingtalk connections/open response invalid") unless hash
          endpoint = hash["endpoint"]?.try(&.as_s?).to_s.strip
          ticket = hash["ticket"]?.try(&.as_s?).to_s.strip
          if endpoint.empty? || ticket.empty?
            raise StreamOpenError.new("dingtalk connections/open response missing endpoint/ticket")
          end
          ConnectionInfo.new(endpoint, ticket)
        end

        private def close_session : Nil
          session = @session_mutex.synchronize do
            current = @session
            @session = nil
            current
          end
          session.try(&.close)
        rescue ex : Exception
          Log.warn { "dingtalk session close failed (account=#{@account.id}): #{ex.class.name}" }
        end
      end

      record ConnectionInfo, endpoint : String, ticket : String
    end
  end
end
