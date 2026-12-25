# spec-external-ok: 钉钉 Stream 长连接运行时断言，全部经 ApiTransport /
# WsConnector / WsSession / sleeper 替身零网络、零真实凭据（M10.3-WP2 #888）。
require "spec"
require "json"
require "log"
require "digest/sha256"
require "./spec_helper"

describe DtCh::StreamAdapter do
  it "open handshake posts clientId/clientSecret/subscriptions and appends encoded ticket" do
    store, vault, _dt = dt_env("handshake")
    api = FakeDtApi.new([dt_open_ok(endpoint: "wss://wss-open-connection.dingtalk.com/connect", ticket: "t 1/+&=")])
    connector = FakeDtConnector.new([FakeDtSession.new])
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      api.urls.should eq(["https://api.dingtalk.com/v1.0/gateway/connections/open"])
      api.timeouts.should eq([10])
      body = JSON.parse(api.bodies.first).as_h
      body["clientId"].as_s.should eq("ding-client-1")
      body["clientSecret"].as_s.should eq("sec-ding-secret")
      body["subscriptions"].as_a.should eq([
        JSON.parse(%({"topic":"/v1.0/im/bot/messages/get","type":"CALLBACK"})),
      ])
      connector.urls.should eq([
        "wss://wss-open-connection.dingtalk.com/connect?ticket=t+1%2F%2B%26%3D",
      ])
      adapter.health.should eq("online")
    end
  end

  it "CALLBACK valid text: row committed before ACK, then Bus event, then dispatched=1" do
    store, vault, dt_store = dt_env("callback")
    bus = DtBus::Bus.new
    at_ack = [] of {String, Bool, Int32, String}
    on_send = ->(frame : String) do
      row = dt_store.incoming_find("main", "dingtalk:main:msg-1")
      at_ack << {frame, !row.nil?, row.try(&.dispatched) || -1, row.try(&.raw) || ""}
      nil
    end
    session = FakeDtSession.new(on_send)
    api = FakeDtApi.new([dt_open_ok])
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, api, connector)
    event_id = "dingtalk:main:msg-1"
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      session.push(dt_callback_frame(msg_id: "msg-1", content: "hello", message_id: "cb-1", sender_nick: "张三"))
      dt_wait { at_ack.size == 1 }.should be_true
      frame, found, dispatched, raw = at_ack[0]
      found.should be_true
      dispatched.should eq(0) # ACK 时刻已提交、尚未标记发布
      raw.should_not contain(%("sessionWebhook"))
      raw.should_not contain("hook-secret")

      ack = JSON.parse(frame)
      ack["code"].as_i.should eq(200)
      ack["headers"]["messageId"].as_s.should eq("cb-1")
      JSON.parse(ack["data"].as_s)["response"].raw.should be_nil
      frame.should_not contain("hook-secret")
      frame.should_not contain("sec-ding-secret")
      frame.should_not contain("tok-secret")

      event = bus.receive?(2.seconds)
      inbound = event.as?(DtBus::InboundMessage) || fail("expected InboundMessage")
      inbound.event_id.should eq(event_id)
      inbound.channel_type.should eq("dingtalk")
      inbound.account_id.should eq("main")
      inbound.peer.should eq("c2c:staff-1")
      inbound.content.should eq("hello")
      inbound.message_id.should eq("msg-1")
      source = inbound.source || fail("expected source context")
      source.conversation_type.should eq("p2p")
      source.sender_id.should eq("staff-1")
      source.sender_name.should eq("张三")
      bus_json = inbound.to_json
      ["sessionWebhook", "clientSecret", "hook-secret", "sec-ding-secret", "tok-secret"].each do |needle|
        bus_json.should_not contain(needle)
      end
      dt_wait { dt_store.incoming_find("main", event_id).try(&.dispatched) == 1 }.should be_true
      row = dt_store.incoming_find("main", event_id) || fail("expected stored row")
      row.content.should eq("hello")
      row.raw.should_not contain("hook-secret")
      vault.get("dingtalk", "main", DtStore.webhook_key(event_id))
        .should eq("https://oapi.dingtalk.com/robot/sendBySession?session=hook-secret")
    end
  end

  it "SYSTEM ping ACKs opaque with matching messageId; disconnect reconnects with fresh ticket and backoff" do
    store, vault, _dt = dt_env("reconnect")
    api = FakeDtApi.new([
      dt_open_ok(endpoint: "wss://wss-api.dingtalk.com/connect", ticket: "ticket-a"),
      dt_open_ok(endpoint: "wss://wss-open-connection.dingtalk.com/connect", ticket: "ticket-b"),
    ])
    s1 = FakeDtSession.new
    s2 = FakeDtSession.new
    connector = FakeDtConnector.new([s1, s2])
    sleeper = FakeDtSleeper.new
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector, sleeper: sleeper)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      s1.push(dt_system_frame("ping", "ping-1", {"opaque" => JSON::Any.new("opaque-42")}))
      dt_wait { s1.sent.size >= 1 }.should be_true
      ack = JSON.parse(s1.sent[0])
      ack["code"].as_i.should eq(200)
      ack["headers"]["messageId"].as_s.should eq("ping-1")
      JSON.parse(ack["data"].as_s)["opaque"].as_s.should eq("opaque-42")

      s1.push(dt_system_frame("disconnect", "disc-1"))
      dt_wait { connector.urls.size == 2 && adapter.health == "online" }.should be_true
      api.urls.size.should eq(2)
      connector.urls.should eq([
        "wss://wss-api.dingtalk.com/connect?ticket=ticket-a",
        "wss://wss-open-connection.dingtalk.com/connect?ticket=ticket-b",
      ])
      sleeper.delays.should eq([1]) # 成功后重置回初始退避
      s2.push(dt_system_frame("ping", "ping-2", {"opaque" => JSON::Any.new("opaque-2")}))
      dt_wait { s2.sent.size >= 1 }.should be_true
      JSON.parse(s2.sent[0])["headers"]["messageId"].as_s.should eq("ping-2")
    end
  end

  it "failed open retries with capped exponential backoff and never connects" do
    store, vault, _dt = dt_env("backoff")
    api = FakeDtApi.new([DtCh::HttpResult.new(500, "{}")])
    connector = FakeDtConnector.new([] of FakeDtSession)
    sleeper = FakeDtSleeper.new(5.milliseconds)
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector,
      sleeper: sleeper, max_backoff_s: 4)
    dt_run(adapter) do
      dt_wait { sleeper.delays.size >= 4 }.should be_true
      sleeper.delays[0, 4].should eq([1, 2, 4, 4])
      api.urls.size.should be >= 4
      connector.urls.should be_empty
    end
    DtCh::StreamAdapter.next_backoff(1, 60).should eq(2)
    DtCh::StreamAdapter.next_backoff(32, 60).should eq(60)
    DtCh::StreamAdapter.next_backoff(60, 60).should eq(60)
  end

  it "group non-@ has no row/ACK/Bus; group @ is accepted and published" do
    store, vault, dt_store = dt_env("group")
    bus = DtBus::Bus.new
    session = FakeDtSession.new
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      session.push(dt_callback_frame(msg_id: "g0", content: "not me", conversation_type: 2,
        conversation_id: "group-1", is_in_at: false, message_id: "cb-g0"))
      session.push(dt_callback_frame(msg_id: "g1", content: "at me", conversation_type: 2,
        conversation_id: "group-1", is_in_at: true, message_id: "cb-g1"))
      dt_wait { session.sent.size == 1 }.should be_true
      inbound = bus.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("expected group message")
      inbound.event_id.should eq("dingtalk:main:g1")
      inbound.peer.should eq("group:group-1")
      inbound.content.should eq("at me")
      source = inbound.source || fail("expected group source")
      source.conversation_type.should eq("group")
      JSON.parse(session.sent[0])["headers"]["messageId"].as_s.should eq("cb-g1")
      bus.receive?(200.milliseconds).should be_nil
      dt_store.incoming_exists?("dingtalk:main:g0").should be_false
      dt_wait { dt_store.incoming_find("main", "dingtalk:main:g1").try(&.dispatched) == 1 }.should be_true
      dt_store.incoming_unpublished("main").should be_empty
    end
  end

  it "duplicate msgId neither republishes nor overwrites, including after adapter restart" do
    store, vault, dt_store = dt_env("duplicate")
    bus1 = DtBus::Bus.new
    s1 = FakeDtSession.new
    connector1 = FakeDtConnector.new([s1])
    adapter1 = dt_adapter(dt_account, bus1, store, vault, FakeDtApi.new([dt_open_ok]), connector1)
    dt_run(adapter1) do
      dt_wait { connector1.urls.size == 1 && adapter1.health == "online" }.should be_true
      s1.push(dt_callback_frame(msg_id: "dup-1", content: "first", message_id: "cb-1", webhook: "hook-1"))
      s1.push(dt_callback_frame(msg_id: "dup-1", content: "second", message_id: "cb-2", webhook: "hook-2"))
      s1.push(dt_system_frame("ping", "barrier-1", {"opaque" => JSON::Any.new("b1")}))
      dt_wait { dt_sent_ids(s1).includes?("barrier-1") }.should be_true
      inbound = bus1.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("expected one message")
      inbound.event_id.should eq("dingtalk:main:dup-1")
      inbound.content.should eq("first")
      bus1.receive?(200.milliseconds).should be_nil # 重复帧不产生第二条 Bus 事件
      row = dt_store.incoming_find("main", "dingtalk:main:dup-1") || fail("expected dup row")
      row.content.should eq("first")
      row.raw.should_not contain("second")
      dt_wait { dt_store.incoming_find("main", "dingtalk:main:dup-1").try(&.dispatched) == 1 }.should be_true
      vault.get("dingtalk", "main", DtStore.webhook_key("dingtalk:main:dup-1")).should eq("hook-1")
    end

    bus2 = DtBus::Bus.new
    s2 = FakeDtSession.new
    connector2 = FakeDtConnector.new([s2])
    adapter2 = dt_adapter(dt_account, bus2, store, vault, FakeDtApi.new([dt_open_ok]), connector2)
    dt_run(adapter2) do
      dt_wait { connector2.urls.size == 1 && adapter2.health == "online" }.should be_true
      s2.push(dt_callback_frame(msg_id: "dup-1", content: "third", message_id: "cb-3", webhook: "hook-3"))
      s2.push(dt_system_frame("ping", "barrier-2", {"opaque" => JSON::Any.new("b2")}))
      dt_wait { dt_sent_ids(s2).includes?("barrier-2") }.should be_true
      bus2.receive?(300.milliseconds).should be_nil
      row = dt_store.incoming_find("main", "dingtalk:main:dup-1") || fail("expected dup row after restart")
      row.content.should eq("first")
      row.dispatched.should eq(1)
      vault.get("dingtalk", "main", DtStore.webhook_key("dingtalk:main:dup-1")).should eq("hook-1")
    end
  end

  it "startup replay publishes saved undispatched row once and a restart emits nothing" do
    store, vault, dt_store = dt_env("replay")
    entry = dt_pending_entry("main", "replay-1", "replayed")
    dt_store.incoming_save(entry, vault).should be_true
    saved = dt_store.incoming_find("main", entry.event_id) || fail("expected saved row")
    saved.dispatched.should eq(0)
    bus1 = DtBus::Bus.new
    connector1 = FakeDtConnector.new([FakeDtSession.new])
    adapter1 = dt_adapter(dt_account, bus1, store, vault, FakeDtApi.new([dt_open_ok]), connector1)
    dt_run(adapter1) do
      inbound = bus1.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("expected replay")
      inbound.event_id.should eq("dingtalk:main:replay-1")
      inbound.content.should eq("replayed")
      inbound.peer.should eq("c2c:staff-1")
      inbound.to_json.should_not contain("sessionWebhook")
      inbound.to_json.should_not contain("sec-ding-secret")
      connector1.urls.size.should eq(1)
      dt_wait { dt_store.incoming_find("main", entry.event_id).try(&.dispatched) == 1 }.should be_true
      dt_store.incoming_unpublished("main").should be_empty
    end

    bus2 = DtBus::Bus.new
    s2 = FakeDtSession.new
    connector2 = FakeDtConnector.new([s2])
    adapter2 = dt_adapter(dt_account, bus2, store, vault, FakeDtApi.new([dt_open_ok]), connector2)
    dt_run(adapter2) do
      dt_wait { connector2.urls.size == 1 && adapter2.health == "online" }.should be_true
      s2.push(dt_system_frame("ping", "barrier-r2", {"opaque" => JSON::Any.new("x")}))
      dt_wait { dt_sent_ids(s2).includes?("barrier-r2") }.should be_true
      bus2.receive?(300.milliseconds).should be_nil
      row = dt_store.incoming_find("main", entry.event_id) || fail("expected replay row")
      row.dispatched.should eq(1)
    end
  end

  it "rejects non-official endpoint without connecting and does not expose its ticket" do
    store, vault, _dt = dt_env("evil")
    api = FakeDtApi.new([
      DtCh::HttpResult.new(200, %({"endpoint":"wss://evil.example/connect","ticket":"secret-ticket-xyz"})),
    ])
    connector = FakeDtConnector.new([FakeDtSession.new])
    sleeper = FakeDtSleeper.new(100.milliseconds)
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector, sleeper: sleeper)
    mem = Log::MemoryBackend.new
    Log.setup { |config| config.bind "sebas.channels.dingtalk.*", :debug, mem }
    begin
      dt_run(adapter) do
        dt_wait { sleeper.delays.size >= 1 }.should be_true
        connector.urls.should be_empty
        adapter.health.should eq("offline")
      end
      messages = mem.entries.map(&.message.to_s).join("\n")
      messages.should contain("EndpointNotAllowedError")
      ["evil.example", "secret-ticket-xyz", "sec-ding-secret", "tok-secret"].each do |secret|
        messages.should_not contain(secret)
      end
    ensure
      Log.builder.clear
    end
  end

  it "missing client_secret yields reauthorization_required, no open/ws call; send is an error" do
    store, vault, _dt = dt_env("no-secret", secret: nil)
    api = FakeDtApi.new([dt_open_ok])
    connector = FakeDtConnector.new([FakeDtSession.new])
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector, token_provider: nil)
    adapter.token_snapshot.state.should eq("unknown")
    adapter.token_snapshot.expires_at.should be_nil
    result = adapter.send("c2c:staff-1", "hello")
    result.ok?.should be_false
    result.message_id.should be_nil
    result.error.to_s.should contain("dingtalk") # WP3 直发拒绝
    dt_run(adapter) do
      dt_wait { adapter.health == "reauthorization_required" }.should be_true
      api.urls.should be_empty
      connector.urls.should be_empty
    end
  end

  it "start/stop are idempotent and stop unblocks a blocked receive without hanging" do
    store, vault, _dt = dt_env("lifecycle")
    api = FakeDtApi.new([dt_open_ok, dt_open_ok])
    s1 = FakeDtSession.new
    s2 = FakeDtSession.new
    connector = FakeDtConnector.new([s1, s2])
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector)
    adapter.start
    adapter.start
    dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
    sleep 20.milliseconds
    connector.urls.size.should eq(1)
    api.urls.size.should eq(1)
    started = Time.instant
    adapter.stop
    (Time.instant - started).should be < 1.second
    s1.closed?.should be_true
    adapter.health.should eq("stopped")
    adapter.stop # 幂等
    adapter.start
    adapter.start
    dt_wait { connector.urls.size == 2 && adapter.health == "online" }.should be_true
    adapter.stop
    s2.closed?.should be_true
  end

  it "token_snapshot forwards injected provider; credential_fingerprint depends only on client_id" do
    store, vault, _dt = dt_env("snapshot")
    expires_at = Time.utc + 1.hour
    provider = FakeDtTokenProvider.new(
      Sebas::Channels::Common::TokenSnapshot.new("valid", expires_at))
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault,
      FakeDtApi.new([] of DtCh::HttpResult), FakeDtConnector.new([] of FakeDtSession),
      token_provider: provider)
    snapshot = adapter.token_snapshot
    snapshot.state.should eq("valid")
    snapshot.expires_at.should eq(expires_at)
    provider.fetches.should eq(0) # 快照不触发 fetch

    a = dt_adapter(dt_account("acc-a", "shared-client"), DtBus::Bus.new, store, vault,
      FakeDtApi.new([] of DtCh::HttpResult), FakeDtConnector.new([] of FakeDtSession))
    b = dt_adapter(dt_account("acc-b", "shared-client"), DtBus::Bus.new, store, vault,
      FakeDtApi.new([] of DtCh::HttpResult), FakeDtConnector.new([] of FakeDtSession))
    c = dt_adapter(dt_account("acc-c", "other-client"), DtBus::Bus.new, store, vault,
      FakeDtApi.new([] of DtCh::HttpResult), FakeDtConnector.new([] of FakeDtSession))
    a.credential_fingerprint.should eq(b.credential_fingerprint)
    a.credential_fingerprint.should eq(Digest::SHA256.hexdigest("dingtalk:shared-client"))
    c.credential_fingerprint.should_not eq(a.credential_fingerprint)
  end
end
