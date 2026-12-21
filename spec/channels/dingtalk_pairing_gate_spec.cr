# spec-external-ok: 钉钉 Stream 前置入站闸断言，假 transport/session/sleeper
# 零网络、零真实凭据（M10.3-WP4 #890；契约 §7.3/§10）。
require "spec"
require "json"
require "log"
require "./spec_helper"

describe DtCh::StreamAdapter do
  it "pre-inbox gate false: ACK without inbox row or Bus event (unpaired fail-closed)" do
    store, vault, dt_store = dt_env("gate-drop")
    bus = DtBus::Bus.new
    seen = [] of {String, Bool}
    gate = ->(inbound : DtCh::NormalizedInbound, replay : Bool) do
      seen << {inbound.content, replay}
      false
    end
    session = FakeDtSession.new
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      inbound_gate: gate)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      session.push(dt_callback_frame(msg_id: "drop-1", content: "SECRET-CODE", message_id: "cb-drop-1"))
      dt_wait { dt_sent_ids(session).includes?("cb-drop-1") }.should be_true
      seen.should eq([{"SECRET-CODE", false}])
      dt_store.incoming_exists?("dingtalk:main:drop-1").should be_false
      dt_store.incoming_unpublished("main").should be_empty
      bus.receive?(200.milliseconds).should be_nil
      ack = JSON.parse(session.sent.first)
      ack["code"].as_i.should eq(200)
      JSON.parse(ack["data"].as_s)["response"].raw.should be_nil
      session.sent.first.should_not contain("SECRET-CODE")
    end
  end

  it "gate exception fails closed: ACK, no inbox row, no Bus, log class only" do
    store, vault, dt_store = dt_env("gate-error")
    bus = DtBus::Bus.new
    gate = ->(_inbound : DtCh::NormalizedInbound, _replay : Bool) do
      raise "gate exploded on SECRET-CODE"
    end
    session = FakeDtSession.new
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      inbound_gate: gate)
    mem = Log::MemoryBackend.new
    Log.setup { |config| config.bind "sebas.channels.dingtalk.*", :debug, mem }
    begin
      dt_run(adapter) do
        dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
        session.push(dt_callback_frame(msg_id: "err-1", content: "SECRET-CODE", message_id: "cb-err-1"))
        dt_wait { dt_sent_ids(session).includes?("cb-err-1") }.should be_true
        dt_store.incoming_exists?("dingtalk:main:err-1").should be_false
        bus.receive?(200.milliseconds).should be_nil
      end
      messages = mem.entries.map(&.message.to_s).join("\n")
      messages.should contain("dingtalk inbound gate failed fail-closed")
      messages.should_not contain("SECRET-CODE")
    ensure
      Log.builder.clear
    end
  end

  it "gate true keeps order: inbox commit before ACK, then Bus publish and dispatched=1" do
    store, vault, dt_store = dt_env("gate-allow")
    bus = DtBus::Bus.new
    seen = [] of {String, Bool}
    gate = ->(inbound : DtCh::NormalizedInbound, replay : Bool) do
      seen << {inbound.content, replay}
      true
    end
    at_ack = false
    session = FakeDtSession.new(->(_frame : String) do
      if dt_store.incoming_exists?("dingtalk:main:allow-1")
        at_ack = true
      end
      nil
    end)
    connector = FakeDtConnector.new([session])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      inbound_gate: gate)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      session.push(dt_callback_frame(msg_id: "allow-1", content: "hello", message_id: "cb-allow-1"))
      event = bus.receive?(2.seconds).as?(DtBus::InboundMessage) || fail("expected allowed event")
      event.event_id.should eq("dingtalk:main:allow-1")
      seen.should eq([{"hello", false}])
      at_ack.should be_true
      dt_wait { dt_store.incoming_find("main", "dingtalk:main:allow-1").try(&.dispatched) == 1 }.should be_true
    end
  end

  it "replay also passes the gate: replay=true false marks dispatched without publishing Bus" do
    store, vault, dt_store = dt_env("gate-replay")
    pending = dt_pending_entry("main", "replay-gated", "SECRET-CODE")
    dt_store.incoming_save(pending, vault).should be_true
    bus = DtBus::Bus.new
    seen = [] of {String, Bool}
    gate = ->(inbound : DtCh::NormalizedInbound, replay : Bool) do
      seen << {inbound.content, replay}
      false
    end
    connector = FakeDtConnector.new([FakeDtSession.new])
    adapter = dt_adapter(dt_account, bus, store, vault, FakeDtApi.new([dt_open_ok]), connector,
      inbound_gate: gate)
    dt_run(adapter) do
      dt_wait { connector.urls.size == 1 && adapter.health == "online" }.should be_true
      dt_wait { dt_store.incoming_find("main", pending.event_id).try(&.dispatched) == 1 }.should be_true
      seen.should eq([{"SECRET-CODE", true}])
      bus.receive?(200.milliseconds).should be_nil
      dt_store.incoming_unpublished("main").should be_empty
    end
  end
end
