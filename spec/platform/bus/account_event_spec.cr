# spec-external-ok: 纯内存事件对象 JSON/构造兼容用例，无外部依赖
require "spec"
require "json"
require "../../../src/platform/bus/bus"

module Sebas
  describe "Bus::AccountEvent previous_kind（M12.6-WP4 #1068 E12）" do
    it "旧四参构造尾置默认 nil；新五参可携带前一个状态" do
      legacy = Platform::Bus::AccountEvent.new("evt-1", "email", "acc-1", "health.online")
      legacy.previous_kind.should be_nil
      legacy.event_id.should eq("evt-1")
      legacy.kind.should eq("health.online")

      current = Platform::Bus::AccountEvent.new(
        "evt-2", "email", "acc-1", "health.offline", previous_kind: "online"
      )
      current.previous_kind.should eq("online")
      current.kind.should eq("health.offline")
    end

    it "旧 JSON（无 previous_kind 键）可解析；新 JSON 往返保留 previous_kind" do
      legacy_json = %({"event_id":"evt-old","channel_type":"email","account_id":"acc-1","kind":"health.backoff"})
      legacy = Platform::Bus::AccountEvent.from_json(legacy_json)
      legacy.event_id.should eq("evt-old")
      legacy.channel_type.should eq("email")
      legacy.account_id.should eq("acc-1")
      legacy.kind.should eq("health.backoff")
      legacy.previous_kind.should be_nil

      current = Platform::Bus::AccountEvent.new(
        "evt-new", "email", "acc-2", "health.online", previous_kind: "offline"
      )
      round_trip = Platform::Bus::AccountEvent.from_json(current.to_json)
      round_trip.previous_kind.should eq("offline")
      round_trip.kind.should eq("health.online")
      round_trip.account_id.should eq("acc-2")
    end

    it "总线透传 AccountEvent 且保留 previous_kind" do
      bus = Platform::Bus::Bus.new(4)
      begin
        event = Platform::Bus::AccountEvent.new(
          "evt-bus", "lark", "acc-bus", "health.online", previous_kind: "registered"
        )
        bus.publish(event)
        received = bus.receive?(1.second).should be_a(Platform::Bus::AccountEvent)
        received.previous_kind.should eq("registered")
        received.kind.should eq("health.online")
      ensure
        bus.close
      end
    end
  end
end
