# spec-external-ok: QQ WSS 断线与 Resume 的协议形状断言，全部替身零网络
# （M10.2-WP9 #883 故障注入；真实断线留真机走查）。
require "spec"
require "json"
require "file_utils"
require "../../src/channels/qqbot/gateway"
require "../../src/platform/store/qqbot_store"
require "../../src/platform/store/store"
require "../../src/platform/bus/bus"
require "../../src/platform/keys/vault"
require "../../src/platform/keys/win_credential_manager"

# 记录 connect_and_identify 收到的 last_seq（断线重连续传断言）。
class ResumeRecordingApi < Sebas::Channels::Qqbot::Transport::ApiTransport
  getter calls = [] of String

  def post_json(url : String, body : Hash(String, JSON::Any),
                token : String?, timeout_s : Int32) : Sebas::Channels::Qqbot::Transport::HttpResult
    @calls << url
    Sebas::Channels::Qqbot::Transport::HttpResult.new(200, %({"access_token":"tok","expires_in":"7200"}))
  end

  def get_json(url : String, token : String?,
               timeout_s : Int32) : Sebas::Channels::Qqbot::Transport::HttpResult
    @calls << url
    Sebas::Channels::Qqbot::Transport::HttpResult.new(200, %({"url":"wss://api.sgroup.qq.com/ws"}))
  end
end

class ResumeRecordingWs < Sebas::Channels::Qqbot::Transport::WsTransport
  getter seen_last_seq = [] of Int64
  getter seen_session_ids = [] of String?

  def connect_and_identify(wss_url : String, token : String,
                           intents : Int64, session_id : String?,
                           last_seq : Int64) : {String, Int64, Int32}
    @seen_last_seq << last_seq
    @seen_session_ids << session_id
    {"sess-#{seen_last_seq.size}", last_seq, 30}
  end

  def next_dispatch : {JSON::Any, Int64}?
    nil # 无帧 → listener 断线重连（run_loop 的退避路径）
  end
end

# 模拟服务端对 Resume 回 op9 Invalid Session：带 session 的连接抛错，无 session
# 的 Identify 成功；用于断言适配器清掉持久化 session 后改走 Identify。
class ResumeRejectingWs < Sebas::Channels::Qqbot::Transport::WsTransport
  getter seen_session_ids = [] of String?

  def connect_and_identify(wss_url : String, token : String,
                           intents : Int64, session_id : String?,
                           last_seq : Int64) : {String, Int64, Int32}
    @seen_session_ids << session_id
    if session_id
      raise Sebas::Channels::Qqbot::Transport::WsSessionInvalidError.new("invalid session")
    end
    {"sess-new", last_seq, 30}
  end

  def next_dispatch : {JSON::Any, Int64}?
    nil
  end
end

private def resume_env(tag : String)
  root = Path[Dir.tempdir, "sebas-qq-resume", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  ::Sebas::Platform::Store::QqbotStore.ensure_runtime_schema(store.db)
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  vault.set("qqbot", "main", "app_secret", "sec")
  account = ::Sebas::Platform::Config::QqbotAccount.from_yaml(%(id: main\napp_id: app1\napi_base_url: https://api.bot.qq.com))
  {store, vault, account}
end

describe "QQ WSS 断线与 Resume（M10.2-WP9 #883 故障注入）" do
  it "session 持久化后重连：connect_and_identify 收到续传 last_seq" do
    store, vault, account = resume_env("resume")
    sessions = ::Sebas::Platform::Store::QqbotStore.new(store.db)
    # 首次会话（模拟断线前的最后已处理 s=7）
    sessions.session_save("main", "sess-1", 7_i64)

    ws = ResumeRecordingWs.new
    api = ResumeRecordingApi.new
    adapter = Sebas::Channels::Qqbot::GatewayAdapter.new(account, Sebas::Platform::Bus::Bus.new, store, vault,
      api_transport: api, ws_transport: ws,
      clock: -> { 1_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 1.millisecond })
    adapter.start
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && ws.seen_last_seq.empty?
      sleep 1.millisecond
    end
    adapter.stop
    # 重连握手必须带持久化的续传点（§6.3 Resume 口径）
    ws.seen_last_seq.should contain(7_i64)
    ws.seen_session_ids.should contain("sess-1")
    (sessions.session_find("main").try(&.session_id) || "").should start_with("sess-")
  end

  it "无历史 session 时 last_seq 从 0 起（首连 Identify）" do
    store, vault, account = resume_env("first")
    ws = ResumeRecordingWs.new
    adapter = Sebas::Channels::Qqbot::GatewayAdapter.new(account, Sebas::Platform::Bus::Bus.new, store, vault,
      api_transport: ResumeRecordingApi.new, ws_transport: ws,
      clock: -> { 1_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 1.millisecond })
    adapter.start
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && ws.seen_last_seq.empty?
      sleep 1.millisecond
    end
    adapter.stop
    ws.seen_last_seq.first?.should eq(0_i64)
    ws.seen_session_ids.first?.should be_nil
  end

  it "Resume 被 op9 拒绝后清持久化 session，下一次连接改走 Identify" do
    store, vault, account = resume_env("rejected")
    sessions = ::Sebas::Platform::Store::QqbotStore.new(store.db)
    sessions.session_save("main", "sess-old", 4_i64)
    ws = ResumeRejectingWs.new
    adapter = Sebas::Channels::Qqbot::GatewayAdapter.new(account, Sebas::Platform::Bus::Bus.new, store, vault,
      api_transport: ResumeRecordingApi.new, ws_transport: ws,
      clock: -> { 1_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 1.millisecond })
    adapter.start
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && !ws.seen_session_ids.includes?(nil)
      sleep 1.millisecond
    end
    adapter.stop
    ws.seen_session_ids.first?.should eq("sess-old")
    ws.seen_session_ids.should contain(nil)
  end
end
