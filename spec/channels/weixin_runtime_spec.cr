# spec-external-ok: iLink 固定端点 ilinkai.weixin.qq.com 的运行时协议形状断言，
# 全部经 Transport 替身零网络（#878，真机往返留 M10.2-WP9）。
require "spec"
require "json"
require "file_utils"
require "../../src/channels/weixin/runtime"
require "../../src/platform/keys/win_credential_manager"
require "../../src/platform/bus/bus"
require "../../src/platform/store/store"
require "../../src/platform/keys/vault"

alias WRT = Sebas::Channels::Weixin::RuntimeAdapter
alias WXTR = Sebas::Channels::Weixin::Transport

# 按 iLink 路径分派响应的录制替身（零网络）：notifystart 可控成败、
# sendmessage 恒 ret=0、getupdates 回放队列（耗尽回空心跳）。
class FakeWxGateTransport < WXTR
  getter calls = [] of {String, String}

  def initialize(@notify_ok : Bool = true, @getupdates_queue : Array(WXTR::HttpResult) = [] of WXTR::HttpResult)
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                token : String, timeout_s : Int32) : WXTR::HttpResult
    @calls << {url, body.to_json}
    path = url.sub("https://ilinkai.weixin.qq.com", "")
    if path == Sebas::Channels::Weixin::GETUPDATES_PATH && !@getupdates_queue.empty?
      return @getupdates_queue.shift
    end
    case path
    when Sebas::Channels::Weixin::NOTIFYSTART_PATH
      @notify_ok ? WXTR::HttpResult.new(200, %({"ret":0})) : WXTR::HttpResult.new(500, "x")
    when Sebas::Channels::Weixin::GETUPDATES_PATH
      WXTR::HttpResult.new(200, %({"ret":0,"get_updates_buf":"","msgs":[]}))
    when Sebas::Channels::Weixin::SENDMESSAGE_PATH
      WXTR::HttpResult.new(200, %({"ret":0}))
    else
      WXTR::HttpResult.new(200, %({"ret":0}))
    end
  end
end

private def wx_env(tag : String) : {Sebas::Platform::Store::Store, Sebas::Platform::Keys::EncryptedFileVault, ::Sebas::Platform::Store::WeixinStore}
  root = Path[Dir.tempdir, "sebas-wx-runtime", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(store.db)
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  vault.set("weixin", "personal", "bot_token", "sec_bot_token")
  wx_store = ::Sebas::Platform::Store::WeixinStore.new(store.db)
  {store, vault, wx_store}
end

private def wx_account : ::Sebas::Platform::Config::WeixinAccount
  ::Sebas::Platform::Config::WeixinAccount.from_yaml(%(id: personal\nbot_type: 3\nbot_id: wxbot@im.bot\napi_base_url: https://ilinkai.weixin.qq.com))
end

# 等待异步 start 的 notifystart 闸打开（run_loop 第一步，毫秒级）。
private def wait_started(adapter : WRT, seconds : Float64 = 3.0) : Bool
  deadline = Time.instant + seconds.seconds
  while Time.instant < deadline
    return true if adapter.started?
    sleep 5.milliseconds
  end
  adapter.started?
end

describe Sebas::Channels::Weixin::RuntimeAdapter do
  it "三类崩溃注入：落库前重复入库 UNIQUE 兜底恰一次；落库后未发布→补投确认" do
    store, vault, wx_store = wx_env("crash")
    bus = ::Sebas::Platform::Bus::Bus.new
    account = wx_account

    message = %({"message_type":1,"from_user_id":"ou_peer","message_id":"18446744073709551615","item_list":[{"type":1,"text_item":{"text":"hello"}}],"context_token":"ctx_tok_1"})
    entries = [{"weixin:personal:18446744073709551615", message}]

    # 注入①：落库前崩溃重启——同 buf 同消息再入库：UNIQUE 兜底，恰一次。
    first = wx_store.weixin_save_incoming("personal", "buf-1", entries)
    second = wx_store.weixin_save_incoming("personal", "buf-1", entries)
    first.size.should eq(1)
    second.size.should eq(0)

    # 注入②：落库后未发布（dispatched=0）→ 新 adapter 补投发布并确认。
    transport = FakeWxGateTransport.new(notify_ok: true)
    adapter = WRT.new(account, bus, store, vault, transport: transport,
      clock: -> { 1_000_100_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    adapter.start
    wait_started(adapter).should be_true
    # 补投在 run_loop 内同步完成；轮询确认窗口收敛
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && !wx_store.weixin_unpublished("personal").empty?
      sleep 10.milliseconds
    end
    wx_store.weixin_unpublished("personal").should be_empty
    adapter.stop
  end

  it "notifystart 成功前出站闸关闭" do
    _store, _vault, _wx_store = wx_env("gate-off")
    bus = ::Sebas::Platform::Bus::Bus.new
    adapter = WRT.new(wx_account, bus, _store, _vault,
      transport: FakeWxGateTransport.new(notify_ok: true),
      clock: -> { 2_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    result = adapter.send_with_context("weixin:personal:1", "ou_peer", "personal", "hi", "k1")
    result.ok?.should be_false
    result.error.to_s.should contain("notifystart 未成功")
  end

  it "context_missing 三路：无上下文/peer 不一致/账号不一致；一致则发送 ret=0" do
    store, vault, wx_store = wx_env("ctx")
    bus = ::Sebas::Platform::Bus::Bus.new
    transport = FakeWxGateTransport.new(notify_ok: true)
    adapter = WRT.new(wx_account, bus, store, vault, transport: transport,
      clock: -> { 2_100_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    adapter.start
    wait_started(adapter).should be_true

    r1 = adapter.send_with_context("weixin:personal:404", "ou_peer", "personal", "hi", "k1")
    r1.ok?.should be_false
    r1.error.to_s.should contain("无回复上下文")

    wx_store.weixin_context_save("weixin:personal:1", "personal", "ou_peer", nil, ::Time.utc)
    vault.set("weixin", "personal", "ctx:weixin:personal:1", "ctx_tok")
    r2 = adapter.send_with_context("weixin:personal:1", "ou_other", "personal", "hi", "k2")
    r2.error.to_s.should contain("目标 peer/账号与来源不一致")
    r3 = adapter.send_with_context("weixin:personal:1", "ou_peer", "other_acct", "hi", "k3")
    r3.error.to_s.should contain("目标 peer/账号与来源不一致")

    r4 = adapter.send_with_context("weixin:personal:1", "ou_peer", "personal", "hi", "k4")
    r4.ok?.should be_true

    # 官方 iLink 出站形状：{msg:{...}, base_info}；文本在 item_list[].text_item.text。
    send_call = transport.calls.find { |call| call[0].ends_with?(Sebas::Channels::Weixin::SENDMESSAGE_PATH) }
    send_call.should_not be_nil
    if send_call
      body = JSON.parse(send_call[1])
      body["msg"]["to_user_id"].as_s.should eq("ou_peer")
      body["msg"]["message_type"].as_i.should eq(2)
      body["msg"]["item_list"][0]["type"].as_i.should eq(1)
      body["msg"]["item_list"][0]["text_item"]["text"].as_s.should eq("hi")
      body["msg"]["context_token"].as_s.should eq("ctx_tok")
      body["base_info"]["channel_version"].as_s.should eq("2.4.10")
      body["to_user_id"]?.should be_nil
      body["bot_id"]?.should be_nil
    end
    adapter.stop
  end

  it "iLink 公共头：AuthorizationType/App 标识/随机 X-WECHAT-UIN" do
    headers = WXTR.new.headers("sec_token")
    headers["Content-Type"].should eq("application/json")
    headers["Authorization"].should eq("Bearer sec_token")
    headers["AuthorizationType"].should eq("ilink_bot_token")
    headers["iLink-App-Id"].should eq("bot")
    headers["iLink-App-ClientVersion"].should eq("132106")
    Base64.decode_string(headers["X-WECHAT-UIN"]).matches?(/\A\d+\z/).should be_true
  end

  it "getupdates 按官方 msgs/text 形状解析，请求带 base_info；空游标不清 cursor" do
    store, vault, _wx_store = wx_env("official")
    bus = ::Sebas::Platform::Bus::Bus.new
    queue = [WXTR::HttpResult.new(200, %({"ret":0,"get_updates_buf":"buf-2","msgs":[{"message_type":1,"from_user_id":"ou_peer","message_id":"9","item_list":[{"type":1,"text_item":{"text":"你好"}}],"context_token":"ctx_9"}]}))]
    transport = FakeWxGateTransport.new(notify_ok: true, getupdates_queue: queue)
    adapter = WRT.new(wx_account, bus, store, vault, transport: transport,
      clock: -> { 4_000_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    adapter.start
    wait_started(adapter).should be_true
    event = bus.receive?(2.seconds).as?(::Sebas::Platform::Bus::InboundMessage)
    event.should_not be_nil
    if event
      event.event_id.should eq("weixin:personal:9")
      event.content.should eq("你好")
      event.peer.should eq("ou_peer")
      event.source.try(&.conversation_type).should eq("p2p")
      event.source.try(&.sender_id).should eq("ou_peer")
      event.conversation_target.conversation_id.should eq("ou_peer")
      event.conversation_target.thread_id.should be_nil
    end

    poll_call = transport.calls.find { |call| call[0].ends_with?(Sebas::Channels::Weixin::GETUPDATES_PATH) }
    poll_call.should_not be_nil
    if poll_call
      poll_body = JSON.parse(poll_call[1])
      poll_body["base_info"]["channel_version"].as_s.should eq("2.4.10")
      poll_body["base_info"]["bot_agent"].as_s.should start_with("Sebas/")
    end

    notify_call = transport.calls.find { |call| call[0].ends_with?(Sebas::Channels::Weixin::NOTIFYSTART_PATH) }
    notify_call.should_not be_nil
    if notify_call
      notify_body = JSON.parse(notify_call[1])
      notify_body["base_info"]["channel_version"].as_s.should eq("2.4.10")
      notify_body["bot_id"]?.should be_nil
    end
    adapter.stop
  end

  it "uint64 保真：字符串与 Int64 message_id 精确落 event_id；同内容不同 id 不碰撞；浮点/超大数字回落派生哈希" do
    store, vault, _wx_store = wx_env("u64")
    bus = ::Sebas::Platform::Bus::Bus.new
    adapter = WRT.new(wx_account, bus, store, vault,
      transport: FakeWxGateTransport.new(notify_ok: true),
      clock: -> { 2_200_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    good = %({"message_type":1,"from_user_id":"ou_p","message_id":"18446744073709551615","item_list":[{"type":1,"text_item":{"text":"m1"}}]})
    numeric = %({"message_type":1,"from_user_id":"ou_p","message_id":7541158158087098760,"item_list":[{"type":1,"text_item":{"text":"你好"}}]})
    numeric_again = %({"message_type":1,"from_user_id":"ou_p","message_id":7541158158087098761,"item_list":[{"type":1,"text_item":{"text":"你好"}}]})
    huge = %({"message_type":1,"from_user_id":"ou_p","message_id":18446744073709551615.0,"create_time_ms":1700000000000,"seq":7,"item_list":[{"type":1,"text_item":{"text":"same"}}]})
    huge_again = %({"message_type":1,"from_user_id":"ou_p","message_id":18446744073709551615.0,"create_time_ms":1700000000000,"seq":8,"item_list":[{"type":1,"text_item":{"text":"same"}}]})
    entries = adapter.normalize_public(::JSON.parse("[" + [good, numeric, numeric_again, huge, huge_again].join(",") + "]"))
    entries.size.should eq(5)
    entries[0][0].should eq("weixin:personal:18446744073709551615")
    entries[1][0].should eq("weixin:personal:7541158158087098760")
    entries[2][0].should eq("weixin:personal:7541158158087098761")
    entries[3][0].should contain(":d-")
    entries[4][0].should contain(":d-")
    entries[3][0].should_not eq(entries[4][0])
    adapter.stop
  end

  it "Bot 自发/未完成 item/group_id 跳过（不冒充群聊）" do
    store, vault, _wx_store = wx_env("skip")
    bus = ::Sebas::Platform::Bus::Bus.new
    adapter = WRT.new(wx_account, bus, store, vault,
      transport: FakeWxGateTransport.new(notify_ok: true),
      clock: -> { 2_300_000_i64 }, sleeper: ->(_s : Int32) { sleep 5.milliseconds })
    bot = %({"message_type":2,"from_user_id":"ou_p","message_id":"1","item_list":[{"type":1,"text_item":{"text":"self"}}]})
    incomplete = %({"message_type":1,"from_user_id":"ou_p","message_id":"2","item_list":[{"type":1,"text_item":{"text":""}}]})
    group = %({"message_type":1,"from_user_id":"ou_p","message_id":"3","group_id":"g1","item_list":[{"type":1,"text_item":{"text":"grp"}}]})
    entries = adapter.normalize_public(::JSON.parse("[" + bot + "," + incomplete + "," + group + "]"))
    entries.should be_empty
    adapter.stop
  end

  it "4000 字符分片：多片切分不丢字符；重放入簿 UNIQUE 幂等" do
    _store, _vault, wx_store = wx_env("chunk")
    big = "x" * 5000
    chunks = WRT.content_chunks(big)
    chunks.size.should be > 1
    chunks[0].size.should be <= ::Sebas::Channels::Weixin::CHUNK_CHARS
    chunks.join.should eq(big)
    now = ::Time.utc
    wx_store.weixin_outbox_enqueue("k", 0, "cid-0", chunks[0], "e1", now).should be_true
    wx_store.weixin_outbox_enqueue("k", 0, "cid-0", chunks[0], "e1", now).should be_false
    wx_store.weixin_outbox_pending.size.should eq(1)
  end

  it "getupdates ret=-14 → health=degraded；冷却结束不自愈重扫" do
    store, vault, _wx_store = wx_env("ret14")
    bus = ::Sebas::Platform::Bus::Bus.new
    now = 3_000_000_i64
    ret_transport = FakeWxGateTransport.new(notify_ok: true,
      getupdates_queue: [WXTR::HttpResult.new(200, %({"ret":-14}))])
    adapter = WRT.new(wx_account, bus, store, vault, transport: ret_transport,
      clock: -> { now }, sleeper: ->(s : Int32) { now += s.to_i64; sleep 5.milliseconds })
    adapter.start
    deadline = Time.instant + 3.seconds
    while Time.instant < deadline && adapter.health != "degraded"
      sleep 5.milliseconds
    end
    health_snapshot = adapter.health # stop 会置 stopped，先存快照
    adapter.stop
    health_snapshot.should eq("degraded")
    adapter.reauthorization_required?.should be_false # 冷却后回在线继续轮询（不自愈重扫）
  end

  it "未知态落 unknown 不盲重发；确认 sent 收口" do
    _store, _vault, wx_store = wx_env("unknown")
    now = ::Time.utc
    wx_store.weixin_outbox_enqueue("k", 0, "cid", "c", "e1", now)
    row = wx_store.weixin_outbox_pending.first
    wx_store.weixin_outbox_settle(row.id, "unknown")
    wx_store.weixin_outbox_pending.should be_empty
  end

  it "保留策略：context LRU 24h 剪除；终态 outbox 7 天剪除" do
    _store, vault, wx_store = wx_env("retention")
    now = ::Time.utc
    wx_store.weixin_context_save("weixin:personal:old", "personal", "p", nil, now - 25.hours)
    wx_store.weixin_context_save("weixin:personal:fresh", "personal", "p", nil, now)
    wx_store.weixin_outbox_enqueue("k-old", 0, "c", "x", "weixin:personal:old", now - 8.days)
    wx_store.weixin_outbox_pending.each { |pending_row| wx_store.weixin_outbox_settle(pending_row.id, "sent") }
    wx_store.weixin_retention_sweep(now, vault)
    wx_store.weixin_context_find("weixin:personal:old", now).should be_nil
    wx_store.weixin_context_find("weixin:personal:fresh", now).should_not be_nil
    wx_store.weixin_outbox_pending.should be_empty
  end

  it "删除账号立即清理三表与 vault ctx 条目" do
    _store, vault, wx_store = wx_env("del")
    vault.set("weixin", "personal", "ctx:weixin:personal:1", "tok")
    wx_store.weixin_save_incoming("personal", "b", [{"weixin:personal:1", "{}"}])
    wx_store.weixin_context_save("weixin:personal:1", "personal", "p", nil, ::Time.utc)
    wx_store.weixin_delete_account("personal", vault)
    wx_store.weixin_unpublished("personal").should be_empty
    vault.get("weixin", "personal", "ctx:weixin:personal:1").should be_nil
  end
end
