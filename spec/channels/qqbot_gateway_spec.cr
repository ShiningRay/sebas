# spec-external-ok: QQ Gateway 固定端点 api.bot.qq.com / bots.qq.com 的协议形状
# 断言，全部经替身零网络（#879，真实 C2C 与群聊 @ 往返留 M10.2-WP9）。
require "spec"
require "json"
require "file_utils"
require "http/server"
require "../../src/channels/qqbot/gateway"
require "../../src/platform/store/qqbot_store"
require "../../src/platform/bus/bus"
require "../../src/platform/keys/vault"
require "../../src/platform/keys/win_credential_manager"

alias QNS = Sebas::Channels::Qqbot

# API 替身：回放预置 HTTP 响应，记录请求（零网络）。
class FakeQqApiTransport < QNS::Transport::ApiTransport
  getter calls = [] of {String, String, String?}

  def initialize(@responses : Array({String, QNS::Transport::HttpResult}))
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                token : String?, timeout_s : Int32) : QNS::Transport::HttpResult
    @calls << {"POST", url, token}
    respond(url)
  end

  def get_json(url : String, token : String?,
               timeout_s : Int32) : QNS::Transport::HttpResult
    @calls << {"GET", url, token}
    respond(url)
  end

  private def respond(url : String) : QNS::Transport::HttpResult
    @responses.each do |entry|
      next unless url.includes?(entry[0])
      return entry[1]
    end
    QNS::Transport::HttpResult.new(200, %({"ret":0}))
  end
end

# WS 替身：Identify 回 session/seq，next_dispatch 回放帧队列（零网络）。
class FakeQqWsTransport < QNS::Transport::WsTransport
  getter frames = [] of {JSON::Any, Int64}
  getter seen_session_ids = [] of String?

  def initialize(@session_id : String, @frames : Array({JSON::Any, Int64}))
  end

  def connect_and_identify(wss_url : String, token : String,
                           intents : Int64, session_id : String?,
                           last_seq : Int64) : {String, Int64, Int32}
    @seen_session_ids << session_id
    {@session_id, last_seq.to_i64, 30}
  end

  def next_dispatch : {JSON::Any, Int64}?
    frame = @frames.shift?
    return unless frame
    frame
  end
end

private def qq_env(tag : String) : {Sebas::Platform::Store::Store, ::Sebas::Platform::Keys::EncryptedFileVault}
  root = Path[Dir.tempdir, "sebas-qq-gateway", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  ::Sebas::Platform::Store::QqbotStore.ensure_runtime_schema(store.db)
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  vault.set("qqbot", "main", "app_secret", "sec_qq")
  {store, vault}
end

private def qq_account : ::Sebas::Platform::Config::QqbotAccount
  ::Sebas::Platform::Config::QqbotAccount.from_yaml(%(id: main\napp_id: app123\napi_base_url: https://api.bot.qq.com))
end

describe Sebas::Channels::Qqbot do
  describe "HttpApiTransport 鉴权头" do
    it "GET /gateway 用 QQBot 方案（非 Bearer）" do
      seen = Channel(String).new(1)
      server = HTTP::Server.new do |context|
        seen.send("#{context.request.method} #{context.request.headers["Authorization"]?}")
        context.response.content_type = "application/json"
        context.response.print %({"url":"wss://api.sgroup.qq.com/websocket"})
      end
      address = server.bind_tcp("127.0.0.1", 0)
      spawn { server.listen }
      begin
        result = QNS::Transport::HttpApiTransport.new.get_json(
          "http://127.0.0.1:#{address.port}/gateway", "tok_1", 10)
        result.status.should eq(200)
        seen.receive.should eq("GET QQBot tok_1")
      ensure
        server.close
      end
    end
  end

  describe "peer 编码（§6.3）" do
    it "官方 C2C 的 author.user_openid 与群聊 group_openid → peer" do
      c2c_payload = JSON.parse(%({"id":"m1","author":{"user_openid":"ou_c2c"},"content":"hi"}))
      grp_payload = JSON.parse(%({"group_openid":"og_grp"}))
      QNS.peer_for("C2C_MESSAGE_CREATE", c2c_payload).should eq("c2c:ou_c2c")
      QNS.peer_for("GROUP_AT_MESSAGE_CREATE", grp_payload).should eq("group:og_grp")
      QNS.peer_for("C2C_MESSAGE_CREATE", JSON.parse(%({}))).should be_nil
    end

    it "同值 ID 在 c2c: 与 group: 下不串聊（peer 前缀隔离）" do
      QNS.peer_for("C2C_MESSAGE_CREATE", JSON.parse(%({"author":{"user_openid":"same"}}))).should_not eq(
        QNS.peer_for("GROUP_AT_MESSAGE_CREATE", JSON.parse(%({"group_openid":"same"}))))
    end
  end

  describe "event_id（§6.3）" do
    it "有 packet.id → qqbot:<acct>:<id>；缺 id → 派生哈希；两路不串" do
      payload = JSON.parse(%({"author":{"user_openid":"ou_a"},"timestamp":"1700"}))
      id1 = QNS.event_id("main", "pkt-9", "C2C_MESSAGE_CREATE", payload, "hello")
      id1.should eq("qqbot:main:pkt-9")
      id2 = QNS.event_id("main", nil, "C2C_MESSAGE_CREATE", payload, "hello")
      id2.should contain(":d-")
      id3 = QNS.event_id("main", nil, "C2C_MESSAGE_CREATE", payload, "hello")
      id3.should eq(id2) # 同输入派生稳定
      id4 = QNS.event_id("main", nil, "C2C_MESSAGE_CREATE", payload, "world")
      id4.should_not eq(id2) # 内容变化 → 派生变化
    end
  end

  describe "close code 分流（§6.3）" do
    it "协议错误码分流：不可重连 fatal、4008/4009 retryable、4006/4007/49xx 要 Identify" do
      QNS.close_code_fatal?(4004).should be_true
      QNS.close_code_fatal?(4010).should be_true
      QNS.close_code_fatal?(4001).should be_true
      QNS.close_code_fatal?(4002).should be_true
      QNS.close_code_fatal?(4013).should be_true
      QNS.close_code_fatal?(4014).should be_true
      QNS.close_code_fatal?(4914).should be_true
      QNS.close_code_fatal?(4915).should be_true
      QNS.close_code_retryable?(4008).should be_true
      QNS.close_code_retryable?(4009).should be_true
      QNS.close_code_fatal?(4008).should be_false
      QNS.close_code_fatal?(4009).should be_false
      QNS.close_code_requires_identify?(4006).should be_true
      QNS.close_code_requires_identify?(4007).should be_true
      QNS.close_code_requires_identify?(4900).should be_true
      QNS.close_code_requires_identify?(4913).should be_true
      QNS.close_code_requires_identify?(4009).should be_false
    end
  end

  describe "出站形状（§6.3）" do
    it "C2C：/v2/users/{openid}/messages + msg_type=0 + msg_seq + msg_id" do
      body = QNS.outbound_body("c2c:ou_x", "hello", "msg_id_1", 2)
      body["msg_type"].as_i.should eq(0)
      body["msg_seq"].as_i.should eq(2)
      body["msg_id"].as_s.should eq("msg_id_1")
      body["user_openid"].as_s.should eq("ou_x")
      QNS.outbound_path("c2c:ou_x").should contain("/v2/users/ou_x/messages")
    end

    it "群聊：/v2/groups/{group_openid}/messages + group_openid 字段" do
      body = QNS.outbound_body("group:og_g", "hello", nil, 1)
      body["group_openid"].as_s.should eq("og_g")
      body.has_key?("msg_id").should be_false # 无回复上下文不带 msg_id
      QNS.outbound_path("group:og_g").should contain("/v2/groups/og_g/messages")
    end

    it "文本 4000 字符分片不丢字符" do
      big = "字" * 5000
      chunks = QNS.content_chunks(big)
      chunks.size.should be > 1
      chunks.join.should eq(big)
    end
  end

  describe "Gateway 运行时（§6.3 持久化与恢复）" do
    it "Identify 后 session_id + last_seq 持久化；事件入库→发布→确认" do
      store, vault = qq_env("runtime")
      bus = Sebas::Platform::Bus::Bus.new
      api = FakeQqApiTransport.new([
        {"gateway", QNS::Transport::HttpResult.new(200, %({"url":"wss://api.sgroup.qq.com/ws"}))},
        {"getAppAccessToken", QNS::Transport::HttpResult.new(200, %({"access_token":"tok_1","expires_in":"7200"}))},
      ])
      dispatch_frame = {JSON.parse(%({"op":0,"s":7,"id":"evt-7","t":"C2C_MESSAGE_CREATE","d":{"id":"ROBOT1.0_msg","author":{"user_openid":"ou_x"},"content":"hello","timestamp":"2026-12-23T10:00:00+08:00"}})), 7_i64}
      ws = FakeQqWsTransport.new("sess-1", [dispatch_frame])
      account = qq_account

      adapter = WrtQq.new(account, bus, store, vault,
        api_transport: api, ws_transport: ws,
        clock: -> { 1_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
      sessions = ::Sebas::Platform::Store::QqbotStore.new(store.db)
      adapter.start
      deadline = Time.instant + 3.seconds
      while Time.instant < deadline && sessions.events_unpublished("main").empty?
        sleep 5.milliseconds
      end
      adapter.stop

      inbound = bus.receive?(3.seconds)
      inbound.should_not be_nil
      message = inbound.as(Sebas::Platform::Bus::InboundMessage)
      message.peer.should eq("c2c:ou_x")
      message.message_id.should eq("ROBOT1.0_msg")
      message.event_id.should eq("qqbot:main:evt-7")
      message.source.try(&.conversation_type).should eq("p2p")
      message.source.try(&.sender_id).should eq("ou_x")
      message.conversation_target.conversation_id.should eq("c2c:ou_x")
      message.conversation_target.thread_id.should be_nil

      # 事件入库且已确认（入库→发布→mark dispatched，§7 口径；
      # unpublished 为空 = 全部确认）
      total = store.db.query_one("SELECT COUNT(*) FROM qqbot_events", as: Int64)
      total.should eq(1)
      dispatched = store.db.query_one(
        "SELECT dispatched FROM qqbot_events WHERE account_id = 'main'", as: Int64)
      dispatched.should eq(1)
      sessions.events_unpublished("main").should be_empty
      # Identify 成功后会话持久化：FakeQqWs 回 sess-1/seq 7
      sessions.session_find("main").try(&.session_id).should eq("sess-1")
      sessions.session_find("main").try(&.last_seq).should eq(7)
      ws.seen_session_ids.first?.should be_nil
      api.calls.should contain({"GET", "https://api.bot.qq.com/gateway", "tok_1"})
      api.calls.should_not contain({"POST", "https://api.bot.qq.com/gateway", "tok_1"})
    end
  end
end

# 测试辅助：QQ Gateway 适配器别名（带 ws 注入口）
class WrtQq < QNS::GatewayAdapter
end
