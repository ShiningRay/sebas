# spec-external-ok: 钉钉 Stream 运行时 lifecycle / replay / retention 回归断言，
# 经 spec_helper 假 transport/session/sleeper 零网络、零真实凭据（#888）。
require "spec"
require "json"
require "file_utils"
require "./spec_helper"

class RegNotifyingSleeper < FakeDtSleeper
  getter entered = Channel(Int32).new(8)

  def initialize(wait : Time::Span = 10.milliseconds)
    super(wait)
  end

  def call(seconds : Int32) : Nil
    @entered.send(seconds)
    super
  end
end

class RegClock
  property now : ::Time

  def initialize(@now : ::Time)
  end
end

private def reg_db_int(db : ::DB::Database, sql : String, *args) : Int64
  value = 0_i64
  db.query(sql, *args) do |result_set|
    result_set.each { value = result_set.read(Int64) }
  end
  value
end

describe DtCh::StreamAdapter do
  it "B1: an old generation waking from backoff cannot disturb a new generation" do
    store, vault, dt_store = dt_env("gen-isolation")
    bus = DtBus::Bus.new
    sleeper = RegNotifyingSleeper.new(700.milliseconds)
    api = FakeDtApi.new([
      dt_open_ok(ticket: "ticket-old"),
      dt_open_ok(ticket: "ticket-new"),
      dt_open_ok(ticket: "ticket-extra"),
    ])
    s_old = FakeDtSession.new
    s_new = FakeDtSession.new
    connector = FakeDtConnector.new([s_old, s_new])
    adapter = dt_adapter(dt_account, bus, store, vault, api, connector,
      sleeper: sleeper, stop_timeout: 100.milliseconds)
    adapter.start
    begin
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      s_old.push(dt_system_frame("disconnect", "disc-old"))
      delay = select
      when d = sleeper.entered.receive
        d
      when timeout(2.seconds)
        nil
      end
      delay.should eq(1)
      s_old.closed?.should be_true

      stop_started = Time.instant
      adapter.stop
      (Time.instant - stop_started).should be < 700.milliseconds
      adapter.health.should eq("stopped")

      adapter.start
      dt_wait { connector.urls.size == 2 && adapter.health == "online" }.should be_true
      sleep 250.milliseconds # 旧 fiber 的 700ms 退避已醒；它不得重连或关闭新 session
      connector.urls.size.should eq(2)
      api.urls.size.should eq(2)
      s_old.closed?.should be_true
      s_new.closed?.should be_false
      adapter.health.should eq("online")

      s_new.push(dt_callback_frame(msg_id: "post-wake", content: "new generation alive",
        message_id: "cb-post-wake"))
      dt_wait { dt_sent_ids(s_new).includes?("cb-post-wake") }.should be_true
      event = bus.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("expected callback on new generation")
      event.event_id.should eq("dingtalk:main:post-wake")
      event.content.should eq("new generation alive")
      dt_wait { dt_store.incoming_find("main", "dingtalk:main:post-wake").try(&.dispatched) == 1 }.should be_true

      sent_before_stop = s_new.sent.size
      final_stop_started = Time.instant
      adapter.stop
      (Time.instant - final_stop_started).should be < 500.milliseconds
      s_new.closed?.should be_true
      adapter.health.should eq("stopped")
      sleep 50.milliseconds
      s_new.sent.size.should eq(sent_before_stop)
      connector.urls.size.should eq(2)
      api.urls.size.should eq(2)
    ensure
      adapter.stop
    end
  end

  it "B1: stop drains in-flight and queued callbacks before closing the session" do
    store, vault, dt_store = dt_env("drain")
    bus = DtBus::Bus.new
    release_first = Channel(Nil).new(4)
    first_ack = Channel(String).new(1)
    first_pending = Atomic(Bool).new(true)
    on_send = ->(frame : String) do
      if first_pending.swap(false)
        first_ack.send(frame)
        release_first.receive
      end
      nil
    end
    session = FakeDtSession.new(on_send)
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      stop_timeout: 2.seconds)
    stop_done = Channel(Nil).new(1)
    stop_started = Channel(Nil).new(1)
    adapter.start
    begin
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      session.push(dt_callback_frame(msg_id: "drain-1", content: "first", message_id: "cb-drain-1"))
      session.push(dt_callback_frame(msg_id: "drain-2", content: "second", message_id: "cb-drain-2"))
      frame = select
      when f = first_ack.receive
        f
      when timeout(2.seconds)
        nil
      end
      frame.should_not be_nil
      JSON.parse(frame.to_s)["headers"]["messageId"].as_s.should eq("cb-drain-1")
      # 第一帧已提交但不放 ACK；第二帧还在 session 缓冲中未落库。
      dt_store.incoming_exists?("dingtalk:main:drain-1").should be_true
      dt_store.incoming_exists?("dingtalk:main:drain-2").should be_false
      session.sent.size.should eq(1)

      spawn do
        stop_started.send(nil)
        adapter.stop
        stop_done.send(nil)
      end
      select
      when stop_started.receive
      when timeout(2.seconds)
        fail("stop fiber did not start")
      end
      sleep 30.milliseconds
      release_first.send(nil)
      stopped = select
      when stop_done.receive
        true
      when timeout(2.seconds)
        false
      end
      stopped.should be_true
      session.closed?.should be_true
      adapter.health.should eq("stopped")
      dt_sent_ids(session).should eq(["cb-drain-1", "cb-drain-2"])
      dt_wait { dt_store.incoming_find("main", "dingtalk:main:drain-2").try(&.dispatched) == 1 }.should be_true
      row1 = dt_store.incoming_find("main", "dingtalk:main:drain-1") || fail("missing first drained row")
      row2 = dt_store.incoming_find("main", "dingtalk:main:drain-2") || fail("missing second drained row")
      row1.dispatched.should eq(1)
      row2.dispatched.should eq(1)
      dt_store.incoming_unpublished("main").should be_empty
      e1 = bus.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("missing first drained event")
      e2 = bus.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("missing second drained event")
      e1.event_id.should eq("dingtalk:main:drain-1")
      e2.event_id.should eq("dingtalk:main:drain-2")
      bus.receive?(100.milliseconds).should be_nil
    ensure
      release_first.send(nil)
      adapter.stop
    end
  end

  it "B1: health reports offline during backoff between disconnect and reconnect" do
    store, vault, _dt = dt_env("offline-backoff")
    sleeper = RegNotifyingSleeper.new(300.milliseconds)
    api = FakeDtApi.new([dt_open_ok(ticket: "ticket-1"), dt_open_ok(ticket: "ticket-2")])
    s1 = FakeDtSession.new
    s2 = FakeDtSession.new
    connector = FakeDtConnector.new([s1, s2])
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, api, connector, sleeper: sleeper)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      s1.push(dt_system_frame("disconnect", "disc-offline"))
      delay = select
      when d = sleeper.entered.receive
        d
      when timeout(2.seconds)
        nil
      end
      delay.should eq(1)
      adapter.health.should eq("offline")
      s1.closed?.should be_true
      dt_wait { connector.urls.size == 2 && adapter.health == "online" }.should be_true
    end
  end

  it "F1: startup replay drains all 105 undispatched rows across pages" do
    store, vault, dt_store = dt_env("replay-105")
    expected = [] of String
    105.times do |i|
      entry = dt_pending_entry("main", "pending-#{i}", "content-#{i}")
      dt_store.incoming_save(entry, vault).should be_true
      expected << entry.event_id
    end
    expected.size.should eq(105)
    dt_store.incoming_unpublished("main").size.should eq(100) # 单页上限

    bus = DtBus::Bus.new(256)
    connector = FakeDtConnector.new([FakeDtSession.new])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector)
    dt_run(adapter) do
      events = [] of DtBus::InboundMessage
      105.times do
        event = bus.receive?(3.seconds).as?(DtBus::InboundMessage) || fail("expected replayed event")
        events << event
      end
      events.map(&.event_id).should eq(expected)
      events.last.content.should eq("content-104")
      dt_wait { dt_store.incoming_unpublished("main", 500).empty? }.should be_true
      dt_store.incoming_unpublished("main").should be_empty
      bus.receive?(100.milliseconds).should be_nil
    end
  end

  it "F2: runtime retention sweeps old rows and expired webhooks on start and periodically" do
    store, vault, dt_store = dt_env("retention-runtime")
    now = ::Time.utc
    now_ms = now.to_unix_ms
    old_ms = now_ms - 8_i64 * 24 * 3600 * 1000
    clock = RegClock.new(now)
    old = dt_pending_entry("main", "old", "old", webhook: "hook-old", expiry: now_ms + 3_600_000)
    expired = dt_pending_entry("main", "expired", "expired", webhook: "hook-expired", expiry: now_ms - 1000)
    fresh = dt_pending_entry("main", "fresh", "fresh", webhook: "hook-fresh", expiry: now_ms + 3_600_000)
    [old, expired, fresh].each { |entry| dt_store.incoming_save(entry, vault).should be_true }
    dt_store.incoming_mark_dispatched(expired.event_id)
    dt_store.incoming_mark_dispatched(fresh.event_id)
    store.db.exec("UPDATE dingtalk_inbox SET created_at_ms = ? WHERE event_id = ?", old_ms, old.event_id)

    connector = FakeDtConnector.new([FakeDtSession.new])
    adapter = dt_adapter(dt_account, DtBus::Bus.new, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      clock: -> { clock.now }, sweep_interval: 100.milliseconds)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      # 启动 sweep：>7 天行与 vault 密文一起删除；过期 webhook 清掉但行保留；
      # 未过期 webhook 原样保留。
      dt_store.incoming_exists?(old.event_id).should be_false
      vault.get("dingtalk", "main", DtStore.webhook_key(old.event_id)).should be_nil
      dt_store.incoming_exists?(expired.event_id).should be_true
      reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", expired.event_id).should eq(0)
      vault.get("dingtalk", "main", DtStore.webhook_key(expired.event_id)).should be_nil
      dt_store.incoming_exists?(fresh.event_id).should be_true
      reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", fresh.event_id).should eq(1)
      dt_store.incoming_webhook("main", fresh.event_id, vault, now_ms).should eq("hook-fresh")

      # 运行期：时钟越过 sweep_interval 后，由 receive 轮询触发下一轮 retention_sweep。
      late_old = dt_pending_entry("main", "late-old", "late old", webhook: "hook-late-old",
        expiry: now_ms + 3_600_000)
      late_expired = dt_pending_entry("main", "late-expired", "late expired", webhook: "hook-late-expired",
        expiry: now_ms - 1000)
      dt_store.incoming_save(late_old, vault).should be_true
      dt_store.incoming_save(late_expired, vault).should be_true
      dt_store.incoming_mark_dispatched(late_expired.event_id)
      store.db.exec("UPDATE dingtalk_inbox SET created_at_ms = ? WHERE event_id = ?", old_ms, late_old.event_id)
      clock.now = now + 1.hour
      dt_wait { !dt_store.incoming_exists?(late_old.event_id) && vault.get("dingtalk", "main", DtStore.webhook_key(late_expired.event_id)).nil? }.should be_true
      dt_store.incoming_exists?(late_expired.event_id).should be_true
      reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", late_expired.event_id).should eq(0)
      vault.get("dingtalk", "main", DtStore.webhook_key(late_old.event_id)).should be_nil
    end
  end
end
