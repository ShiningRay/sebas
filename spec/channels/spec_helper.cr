# spec-external-ok: 钉钉 Stream 运行时 spec 的共享替身与帧构造助手，零网络、零真实凭据
# （M10.3-WP2 #888；仅被 dingtalk_stream_spec.cr require，不是独立 spec）。
require "json"
require "file_utils"
require "../../src/channels/dingtalk/stream_longconn"
require "../../src/platform/bus/bus"
require "../../src/platform/store/store"
require "../../src/platform/store/dingtalk_store"
require "../../src/platform/keys/vault"
require "../../src/platform/keys/win_credential_manager"

alias DtCh = Sebas::Channels::Dingtalk
alias DtStoreNS = Sebas::Platform::Store
alias DtStore = DtStoreNS::DingtalkStore
alias DtBus = Sebas::Platform::Bus

class FakeDtApi < DtCh::ApiTransport
  getter urls = [] of String
  getter bodies = [] of String
  getter timeouts = [] of Int32

  def initialize(@replies : Array(DtCh::HttpResult))
  end

  def post_json(url : String, body : Hash(String, JSON::Any), timeout_s : Int32) : DtCh::HttpResult
    @urls << url
    @bodies << body.to_json
    @timeouts << timeout_s
    @replies.shift? || DtCh::HttpResult.new(500, "{}")
  end
end

class FakeDtSession < DtCh::WsSession
  getter sent = [] of String
  getter? closed : Bool = false
  @frames = Channel(String).new(64)

  def initialize(@on_send : Proc(String, Nil)? = nil)
  end

  def push(frame : String) : Nil
    @frames.send(frame)
  end

  def receive(timeout : Time::Span? = nil) : String?
    if timeout
      select
      when frame = @frames.receive?
        frame
      when timeout(timeout)
        nil
      end
    else
      @frames.receive?
    end
  end

  def try_receive : String?
    select
    when frame = @frames.receive?
      frame
    else
      nil
    end
  end

  def send(text : String) : Nil
    @sent << text
    @on_send.try(&.call(text))
  end

  def close : Nil
    return if @closed
    @closed = true
    @frames.close
  rescue
    nil
  end
end

class FakeDtConnector < DtCh::WsConnector
  getter urls = [] of String

  def initialize(@sessions : Array(FakeDtSession))
  end

  def connect(url : String) : DtCh::WsSession
    @urls << url
    @sessions.shift? || FakeDtSession.new
  end
end

class FakeDtSleeper
  getter delays = [] of Int32

  def initialize(@wait : Time::Span = 10.milliseconds)
  end

  def call(seconds : Int32) : Nil
    @delays << seconds
    sleep @wait
  end
end

class FakeDtTokenProvider < Sebas::Channels::Common::TokenProvider
  getter fetches = 0

  def initialize(@snapshot_value : Sebas::Channels::Common::TokenSnapshot)
  end

  def token : Sebas::Channels::Common::Token
    @fetches += 1
    Sebas::Channels::Common::Token.new("tok-secret", Time.utc + 1.hour)
  end

  def invalidate : Nil
  end

  def snapshot : Sebas::Channels::Common::TokenSnapshot
    @snapshot_value
  end
end

def dt_env(tag : String, secret : String? = "sec-ding-secret")
  root = Path[Dir.tempdir, "sebas-dt-stream-spec", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  vault.set("dingtalk", "main", "client_secret", secret) if secret
  dt_store = DtStore.new(store.db)
  dt_store.ensure_runtime_schema
  {store, vault, dt_store}
end

def dt_account(id : String = "main", client_id : String = "ding-client-1")
  Sebas::Platform::Config::DingtalkAccount.from_yaml("id: #{id}\nclient_id: #{client_id}\n")
end

def dt_open_ok(endpoint : String = "wss://wss-api.dingtalk.com/connect",
               ticket : String = "ticket-1") : DtCh::HttpResult
  DtCh::HttpResult.new(200, {"endpoint" => endpoint, "ticket" => ticket}.to_json)
end

def dt_adapter(account : Sebas::Platform::Config::DingtalkAccount,
               bus : DtBus::Bus, store : ::Sebas::Platform::Store::Store,
               vault : ::Sebas::Platform::Keys::EncryptedFileVault,
               api : DtCh::ApiTransport, connector : DtCh::WsConnector,
               token_provider : Sebas::Channels::Common::TokenProvider? = Sebas::Channels::Common::StaticTokenProvider.new("tok-secret"),
               sleeper : FakeDtSleeper = FakeDtSleeper.new,
               initial_backoff_s : Int32 = 1, max_backoff_s : Int32 = 4,
               stop_timeout : ::Time::Span = 1.second,
               clock : Proc(::Time) = -> { ::Time.utc },
               sweep_interval : ::Time::Span = 1.hour)
  DtCh::StreamAdapter.new(account, bus, store, vault,
    api_transport: api, ws_connector: connector, token_provider: token_provider,
    initial_backoff_s: initial_backoff_s, max_backoff_s: max_backoff_s,
    stop_timeout: stop_timeout, clock: clock, sweep_interval: sweep_interval,
    sleeper: ->(s : Int32) { sleeper.call(s) })
end

def dt_run(adapter : DtCh::StreamAdapter, &)
  adapter.start
  begin
    yield
  ensure
    adapter.stop
  end
end

def dt_wait(seconds : Float64 = 3.0, &)
  deadline = Time.instant + seconds.seconds
  while Time.instant < deadline
    return true if yield
    sleep 5.milliseconds
  end
  yield
end

def dt_frame(type : String, topic : String, message_id : String,
             data : Hash(String, JSON::Any)) : String
  frame = {
    "type"    => JSON::Any.new(type),
    "headers" => JSON::Any.new({
      "messageId" => JSON::Any.new(message_id),
      "topic"     => JSON::Any.new(topic),
    } of String => JSON::Any),
    "data" => JSON::Any.new(JSON::Any.new(data).to_json),
  } of String => JSON::Any
  JSON::Any.new(frame).to_json
end

def dt_callback_frame(msg_id : String = "msg-1", content : String = "hello",
                      conversation_type : Int32 = 1, conversation_id : String = "conv-1",
                      sender : String = "staff-1", is_in_at : Bool? = nil,
                      sender_nick : String? = nil,
                      message_id : String = "cb-1",
                      webhook : String? = "https://oapi.dingtalk.com/robot/sendBySession?session=hook-secret",
                      expiry : Int64? = nil) : String
  data = {
    "msgId"            => JSON::Any.new(msg_id),
    "msgtype"          => JSON::Any.new("text"),
    "conversationType" => JSON::Any.new(conversation_type),
    "conversationId"   => JSON::Any.new(conversation_id),
    "senderStaffId"    => JSON::Any.new(sender),
    "text"             => JSON::Any.new({"content" => JSON::Any.new(content)}),
  } of String => JSON::Any
  data["senderNick"] = JSON::Any.new(sender_nick) if sender_nick
  data["sessionWebhook"] = JSON::Any.new(webhook) if webhook
  data["sessionWebhookExpiredTime"] = JSON::Any.new(expiry) if expiry
  data["isInAtList"] = JSON::Any.new(is_in_at) unless is_in_at.nil?
  dt_frame("CALLBACK", DtCh::BOT_TOPIC, message_id, data)
end

def dt_system_frame(topic : String, message_id : String,
                    data : Hash(String, JSON::Any) = {} of String => JSON::Any) : String
  dt_frame("SYSTEM", topic, message_id, data)
end

def dt_pending_entry(account_id : String, msg_id : String,
                     content : String, webhook : String? = nil,
                     expiry : Int64? = nil) : DtStoreNS::DingtalkIncoming
  frame = JSON.parse(dt_callback_frame(msg_id: msg_id, content: content,
    webhook: webhook, expiry: expiry))
  data = JSON.parse(frame["data"].as_s)
  n = DtCh.normalize_inbound(account_id, data) || fail("expected normalized pending message")
  DtStoreNS::DingtalkIncoming.new(
    account_id, n.event_id, n.msg_id, n.peer, n.chat_type, n.conversation_id,
    n.conversation_type, n.sender_staff_id, n.sender_corp_id, n.sender_nick,
    n.robot_code, n.content, n.raw, n.session_webhook, n.session_webhook_expired_time)
end

def dt_sent_ids(session : FakeDtSession) : Array(String)
  session.sent.map { |frame| JSON.parse(frame)["headers"]["messageId"].as_s }
end
