# 钉钉 Stream 长连接运行时（M10.3-WP2 #888；契约 §6、§8）。
#
# 每账号一条受监督 fiber；每次建连先 POST connections/open 取新 endpoint 与
# 一次性 ticket，endpoint 只接受官方 WSS 主机。写入顺序：
#   CALLBACK 归一 → 落 inbox（dispatched=0，webhook 加密）→ 提交 →
#   按帧 headers.messageId ACK → 发布 Bus → 置 dispatched=1。
# 启动/重连时循环补投全部未投递行；disconnect 或断线后退避并重新取 ticket。
# 每个 start 持有独立 generation：旧 fiber 的停止/唤醒只作用于自己的
# session 与标志，绝不清除新 generation 的 @running/health/会话。
require "digest/sha256"
require "json"
require "../../platform/bus/bus"
require "../../platform/config/schema"
require "../../platform/store/store"
require "../../platform/store/dingtalk_store"
require "../base"
require "./dingtalk"
require "./transport"
require "./stream_inbound"

module Sebas
  module Channels
    module Dingtalk
      # 一次 start 的生命周期边界。旧 generation 即使超时仍在 sleep/open，
      # 也只能看到自己的 stopped 标志、关闭自己的 session、向自己的 done 发信号。
      class RunGeneration
        getter done = Channel(Nil).new(1)
        @stopped = Atomic(Bool).new(false)
        @session : WsSession?
        @session_mutex = Mutex.new

        def initialize(@account_id : String)
        end

        def running? : Bool
          !@stopped.get
        end

        # 返回 true 仅首次请求停止（幂等 stop 只等待一次）。
        def request_stop : Bool
          !@stopped.swap(true)
        end

        def attach_session(session : WsSession) : Bool
          @session_mutex.synchronize do
            return false unless running?
            @session = session
            true
          end
        end

        def close_session : Nil
          session = @session_mutex.synchronize do
            current = @session
            @session = nil
            current
          end
          session.try(&.close)
        rescue
          nil
        end

        def finish : Nil
          @done.send(nil)
        rescue
          nil
        end
      end

      class StreamAdapter < ChannelAdapter
        include StreamInbound

        Log = ::Sebas::Log.for("channels.dingtalk.stream")

        OPEN_TIMEOUT_S = 10
        RECEIVE_POLL   = 100.milliseconds
        getter health : String = "offline"

        @dingtalk_store : ::Sebas::Platform::Store::DingtalkStore
        @api_transport : ApiTransport
        @ws_connector : WsConnector
        @token_provider : Common::TokenProvider?
        @generation : RunGeneration?
        @inbound_gate : InboundGate?
        @lifecycle_mutex = Mutex.new
        @last_sweep_at : ::Time = ::Time.utc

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
                       @clock : Proc(::Time) = -> { ::Time.utc },
                       @sweep_interval : ::Time::Span = 1.hour,
                       @sleeper : Proc(Int32, Nil) = ->(seconds : Int32) { sleep seconds.seconds },
                       inbound_gate : InboundGate? = nil)
          super(CHANNEL_TYPE, @account.id)
          @api_transport = api_transport
          @ws_connector = ws_connector
          @token_provider = token_provider
          @inbound_gate = inbound_gate
          @dingtalk_store = ::Sebas::Platform::Store::DingtalkStore.new(@store.db)
        end

        # 同 client_id 只允许一条连接（Supervisor 按指纹 park 第二个实例）。
        def credential_fingerprint : String
          Digest::SHA256.hexdigest("dingtalk:#{effective_client_id}")
        end

        def token_snapshot : Common::TokenSnapshot
          @token_provider.try(&.snapshot) || Common::TokenSnapshot.new("unknown", nil)
        end

        # 出站属于 M10.3-WP3；WP2 不提供半套发送，明确报不支持。
        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          SendResult.error("dingtalk outbound not configured (M10.3-WP3)")
        end

        # ---- start/stop 幂等；每次 start 新 generation，stop 只等待/停止自己的。 ----

        def start : Nil
          @lifecycle_mutex.synchronize do
            if current = @generation
              return if current.running?
            end
            @dingtalk_store.ensure_runtime_schema
            generation = RunGeneration.new(@account.id)
            @generation = generation
            @last_sweep_at = @clock.call
            @health = "connecting"
            spawn(name: "sebas-dingtalk-stream-#{@account.id}") { run_loop(generation) }
          end
        end

        def stop : Nil
          generation = @lifecycle_mutex.synchronize { @generation }
          return unless generation
          return unless generation.request_stop

          finished = wait_for_done(generation, @stop_timeout)
          unless finished
            # 有界 drain 超时：关闭该 generation 自己的 session 解除 receive 阻塞；
            # 旧 fiber 即使仍在 open/sleep，也只会看到自己的 stopped 标志后退出。
            generation.close_session
            finished = wait_for_done(generation, 100.milliseconds)
            Log.warn { "dingtalk stop drain timeout (account=#{@account.id})" } unless finished
          end
          @lifecycle_mutex.synchronize do
            @health = "stopped" if @generation.same?(generation)
          end
        end

        private def wait_for_done(generation : RunGeneration, timeout : ::Time::Span) : Bool
          select
          when generation.done.receive
            true
          when timeout(timeout)
            false
          end
        end

        # 退避序列：1s 起、封顶 60s（可注入，spec 用假 sleeper 记录）。
        def self.next_backoff(current : Int32, max : Int32) : Int32
          Math.min(current * 2, max)
        end

        private def next_backoff(current : Int32) : Int32
          self.class.next_backoff(current, @max_backoff_s)
        end

        private def set_health(generation : RunGeneration, state : String) : Nil
          @lifecycle_mutex.synchronize do
            @health = state if @generation.same?(generation)
          end
        end

        private def run_loop(generation : RunGeneration) : Nil
          delay = @initial_backoff_s
          sweep_retention(generation)
          while generation.running?
            connected = false
            begin
              connected = connect_and_serve(generation)
            rescue GenerationStopped
              break
            rescue MissingCredentialError
              set_health(generation, "reauthorization_required") if generation.running?
              Log.warn { "dingtalk stream credentials missing (account=#{@account.id})" }
              break
            rescue ex : Exception
              set_health(generation, "offline") if generation.running?
              # 绝不记录 ex.message：可能含带一次性 ticket 的 URL 或上游细节。
              Log.warn { "dingtalk stream attempt failed (account=#{@account.id}): #{ex.class.name}" }
            ensure
              generation.close_session
            end
            break unless generation.running?
            # 连接结束后（disconnect/连接关闭）到下一次建连之间报告 offline；
            # 只有本次连接成功才重置退避，预连接失败继续指数退避。
            set_health(generation, "offline") if connected
            delay = @initial_backoff_s if connected
            @sleeper.call(delay)
            delay = next_backoff(delay)
          end
        ensure
          generation.close_session
          generation.finish
        end

        # 返回 true 表示本连接曾成功建立（用于重置退避）；连接前失败抛异常。
        private def connect_and_serve(generation : RunGeneration) : Bool
          set_health(generation, "connecting")
          raise GenerationStopped.new unless generation.running?
          provider = ensure_token_provider
          raise MissingCredentialError.new("dingtalk client_secret missing") unless provider
          # token 刷新失败抛 TokenFetchError → 外层按瞬时失败退避重试；快照只在
          # 实际 fetch 后变化，状态查询本身绝不触发网络。
          provider.token
          raise GenerationStopped.new unless generation.running?
          info = open_connection
          raise GenerationStopped.new unless generation.running?
          url = Dingtalk.wss_url(info.endpoint, info.ticket)
          session = @ws_connector.connect(url)
          unless generation.attach_session(session)
            session.close
            raise GenerationStopped.new
          end
          set_health(generation, "online") if generation.running?
          replay_all_pending(generation)
          serve(generation, session)
          true
        ensure
          generation.close_session
        end

        # 有界轮询 receive：停止请求在 100ms 内可见；已到达/已排队的帧先处理
        # 完（in-flight drain）再退出，不丢 transport 已交付的回调。
        private def serve(generation : RunGeneration, session : WsSession) : Nil
          loop do
            raw = session.receive(RECEIVE_POLL)
            if raw.nil?
              break if session.closed? || !generation.running?
              sweep_if_due(generation)
              next
            end
            keep = handle_frame(raw, session)
            break unless keep
            while queued = session.try_receive
              keep = handle_frame(queued, session)
              break unless keep
            end
            break unless keep
            break unless generation.running?
            replay_all_pending(generation)
            sweep_if_due(generation)
          end
        end

        # ---- 保留策略（§8）：启动即扫，运行期按可注入时钟周期扫；清理失败保留
        # webhook_present 标记，由下次 sweep 重试（见 DingtalkStore）。 ----
        private def sweep_retention(generation : RunGeneration) : Nil
          return unless generation.running?
          @dingtalk_store.retention_sweep(@clock.call, @vault)
          @last_sweep_at = @clock.call
        rescue ex : Exception
          Log.warn { "dingtalk retention sweep failed (account=#{@account.id}): #{ex.class.name}" }
        end

        private def sweep_if_due(generation : RunGeneration) : Nil
          return unless @clock.call - @last_sweep_at >= @sweep_interval
          sweep_retention(generation)
        end

        # ---- 凭据 / token / 建连 ----

        private def client_secret : String?
          @vault.get("dingtalk", @account.id, "client_secret").presence
        end

        # 凭据真值经 vault（credential_refs）：client_id 以 vault 为准，测试/旧
        # 配置未写 vault client_id 时回退配置身份字段；secret 只从 vault 取。
        private def effective_client_id : String
          @vault.get("dingtalk", @account.id, "client_id").presence ||
            @account.client_id
        end

        private def ensure_token_provider : Common::TokenProvider?
          return @token_provider if @token_provider
          secret = client_secret
          return unless secret
          provider = Common::DingtalkTokenProvider.new(effective_client_id, secret)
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
            "clientId"      => ::JSON::Any.new(effective_client_id),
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
      end

      record ConnectionInfo, endpoint : String, ticket : String
    end
  end
end
