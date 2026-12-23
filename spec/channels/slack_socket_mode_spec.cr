require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/channels/slack/socket_mode"
require "../../src/platform/store/store"
require "../../src/platform/bus/bus"

# Slack Socket Mode 收信（M8.1-WP5 #141）：落库→ACK→入总线顺序、envelope 排重、
# 非消息事件只 ACK、启动恢复扫描重投未投递事件。
module Sebas
  class SlackFakeTransport < Channels::Slack::SocketTransport
    getter acks = [] of String
    getter pending_at_ack = -1
    getter? closed = false

    def initialize(@store : Platform::Store::Store? = nil)
    end

    def on_message(&block : String -> Nil) : Nil
      @handler = block
    end

    def run : Nil
    end

    def ack(envelope_id : String) : Nil
      @pending_at_ack = @store.try(&.pending_slack_events.size) || -1
      @acks << envelope_id
    end

    def close : Nil
      @closed = true
    end

    def push(raw : String) : Nil
      @handler.try(&.call(raw))
    end

    @handler : Proc(String, Nil)?
  end

  class SlackFakeFactory < Channels::Slack::TransportFactory
    getter transport : SlackFakeTransport

    def initialize(@transport : SlackFakeTransport)
    end

    def open(url : String) : Channels::Slack::SocketTransport
      @transport
    end
  end

  def self.make_slack_store : {Platform::Store::Store, String}
    dir = File.join(Dir.tempdir, "sebas-slack-socket-#{Random::Secure.hex(4)}")
    Dir.mkdir_p(dir)
    {Platform::Store::Store.new(File.join(dir, "gateway.db")), dir}
  end

  def self.slack_envelope(event_id : String, channel : String = "C1", text : String = "hi",
                          thread_ts : String? = nil) : String
    JSON.build do |json|
      json.object do
        json.field "type", "events_api"
        json.field "envelope_id", "Env-#{event_id}"
        json.field "payload" do
          json.object do
            json.field "event_id", event_id
            json.field "team_id", "T1"
            json.field "event" do
              json.object do
                json.field "type", "message"
                json.field "channel", channel
                json.field "ts", "1700000000.000100"
                json.field "user", "U1"
                json.field "text", text
                if thread_ts
                  json.field "thread_ts", thread_ts
                end
              end
            end
          end
        end
      end
    end
  end

  describe "Channels::Slack::SocketModeClient" do
    it "先落库再 ACK 再入总线" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        transport = SlackFakeTransport.new(store)
        client = Channels::Slack::SocketModeClient.new("acc", "xapp-test", store, bus,
          factory: SlackFakeFactory.new(transport))
        transport.on_message { |raw| client.handle_envelope(transport, raw) }
        transport.push(slack_envelope("Ev1", thread_ts: "1700000000.000100"))
        # ACK 时行已落库（ACK 严格晚于持久化）
        transport.pending_at_ack.should be >= 1
        transport.acks.should eq(["Env-Ev1"])
        store.slack_event_dispatched?("Ev1").should be_true
        event = bus.receive?(1.second).as(Platform::Bus::InboundMessage)
        event.channel_type.should eq("slack")
        event.peer.should eq("C1")
        event.content.should eq("hi")
        event.team_id.should eq("T1")
        # 来源上下文：作者 + 按频道 ID 前缀判的会话形态
        event.source.try(&.sender_id).should eq("U1")
        event.source.try(&.conversation_type).should eq("group")
        event.conversation_target.conversation_id.should eq("C1")
        event.conversation_target.sender_id.should eq("U1")
        event.conversation_target.thread_id.should eq("1700000000.000100")
        event.source.try(&.thread_id).should eq("1700000000.000100")
        event.conversation_target.thread_id.should_not eq(event.peer)
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end

    it "同一 event_id 的重投只入总线一次" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        transport = SlackFakeTransport.new(store)
        client = Channels::Slack::SocketModeClient.new("acc", "xapp-test", store, bus,
          factory: SlackFakeFactory.new(transport))
        transport.on_message { |raw| client.handle_envelope(transport, raw) }
        transport.push(slack_envelope("Ev2"))
        transport.push(slack_envelope("Ev2"))
        transport.acks.size.should eq(2) # 每次 envelope 都要 ACK，避免服务端重投
        bus.receive?(1.second).should_not be_nil
        bus.receive?(200.milliseconds).should be_nil
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end

    it "机器人消息与 subtype 消息只 ACK 不落库" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        transport = SlackFakeTransport.new(store)
        client = Channels::Slack::SocketModeClient.new("acc", "xapp-test", store, bus,
          factory: SlackFakeFactory.new(transport))
        transport.on_message { |raw| client.handle_envelope(transport, raw) }
        raw = JSON.build do |json|
          json.object do
            json.field "type", "events_api"
            json.field "envelope_id", "Env-bot"
            json.field "payload" do
              json.object do
                json.field "event_id", "EvBot"
                json.field "event" do
                  json.object do
                    json.field "type", "message"
                    json.field "bot_id", "B1"
                    json.field "channel", "C1"
                    json.field "text", "bot says"
                  end
                end
              end
            end
          end
        end
        transport.push(raw)
        transport.acks.should eq(["Env-bot"])
        store.pending_slack_events(account_id: "acc").should be_empty
        bus.receive?(200.milliseconds).should be_nil
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end

    it "启动恢复扫描重投 ACK 后未入总线的存量事件" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        store.persist_slack_event("Ev3", "acc", "T1", "C2", "1.0", "U2", "pending",
          %({"payload":{"event":{"thread_ts":"1700000000.000200"}}}))
        client = Channels::Slack::SocketModeClient.new("acc", "xapp-test", store, bus,
          factory: SlackFakeFactory.new(SlackFakeTransport.new))
        client.recover_pending
        store.slack_event_dispatched?("Ev3").should be_true
        event = bus.receive?(1.second).as(Platform::Bus::InboundMessage)
        event.event_id.should eq("Ev3")
        event.content.should eq("pending")
        event.source.try(&.sender_id).should eq("U2") # 恢复路径来源上下文同样带出
        event.source.try(&.conversation_type).should eq("group")
        event.source.try(&.thread_id).should eq("1700000000.000200")
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end

    it "来源上下文的会话形态按频道 ID 前缀判：D 一对一、C 频道、G 多人" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        transport = SlackFakeTransport.new(store)
        client = Channels::Slack::SocketModeClient.new("acc", "xapp-test", store, bus,
          factory: SlackFakeFactory.new(transport))
        transport.on_message { |raw| client.handle_envelope(transport, raw) }
        transport.push(slack_envelope("EvD", "D9"))
        transport.push(slack_envelope("EvG", "G7"))
        direct = bus.receive?(1.second).as(Platform::Bus::InboundMessage)
        direct.peer.should eq("D9")
        direct.source.try(&.conversation_type).should eq("p2p")
        multi = bus.receive?(1.second).as(Platform::Bus::InboundMessage)
        multi.source.try(&.conversation_type).should eq("group")
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end
    it "两账号各连各的：A 收的消息不进 B 的待投队列" do
      store, dir = make_slack_store
      begin
        bus = Platform::Bus::Bus.new(16)
        transport_a = SlackFakeTransport.new(store)
        transport_b = SlackFakeTransport.new(store)
        client_a = Channels::Slack::SocketModeClient.new("acc-a", "xapp-a", store, bus,
          factory: SlackFakeFactory.new(transport_a))
        client_b = Channels::Slack::SocketModeClient.new("acc-b", "xapp-b", store, bus,
          factory: SlackFakeFactory.new(transport_b))
        transport_a.on_message { |raw| client_a.handle_envelope(transport_a, raw) }
        transport_b.on_message { |raw| client_b.handle_envelope(transport_b, raw) }
        transport_a.push(slack_envelope("EvA"))
        transport_b.acks.should be_empty
        store.pending_slack_events(account_id: "acc-b").should be_empty
        event = bus.receive?(1.second).as(Platform::Bus::InboundMessage)
        event.account_id.should eq("acc-a")
      ensure
        store.db.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
