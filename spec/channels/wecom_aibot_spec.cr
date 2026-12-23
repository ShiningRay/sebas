# 企微 AIBot 长连接（M8.1-WP3 #233）：mock WSS 服务端验证帧协议、入总线、
# msgid 重连不重放、回复 req_id 透传、errcode typed error、退避序列与被踢下线。
require "spec"
require "http"
require "json"
require "random/secure"
require "file_utils"
require "../../src/channels/wecom/aibot_longconn"
require "../../src/platform/store/store"
require "../../src/platform/bus/bus"
require "../../src/platform/config/schema"

module Sebas
  # mock WSS：记录客户端帧，按 cmd 自动 ack；spec 主动 push 回调/事件。
  class AibotMockServer
    getter frames = [] of String
    getter connections = 0
    property reply_errcode : Int32 = 0
    property send_errcode : Int32 = 0

    @port : Int32
    @mutex = Mutex.new
    @sockets = [] of HTTP::WebSocket
    @server : HTTP::Server

    def initialize
      @mutex = Mutex.new
      @sockets = [] of HTTP::WebSocket
      @server = HTTP::Server.new([HTTP::WebSocketHandler.new do |socket, _ctx|
        register(socket)
        socket.on_message { |message| on_client_frame(message, socket) }
      end])
      address = @server.bind_tcp("127.0.0.1", 0)
      @port = address.port
      spawn do
        @server.listen
      rescue
      end
    end

    def url : String
      "ws://127.0.0.1:#{@port}/"
    end

    def frames_with(cmd : String) : Array(String)
      @mutex.synchronize { @frames.select { |frame| JSON.parse(frame)["cmd"]?.try(&.as_s?) == cmd } }
    end

    def push(raw : String) : Nil
      @mutex.synchronize { @sockets.dup }.each(&.send(raw))
    end

    def push_callback(msgid : String, chatid : String, content : String, req_id : String = "cb-1") : Nil
      push(%({"cmd":"aibot_msg_callback","headers":{"req_id":"#{req_id}"},"body":{"msgid":"#{msgid}","chatid":"#{chatid}","chattype":"group","from":{"userid":"u-1"},"msgtype":"text","text":{"content":"#{content}"}}}))
    end

    def push_kicked : Nil
      push(%({"cmd":"aibot_event_callback","headers":{"req_id":"kick-1"},"body":{"event":{"eventtype":"disconnected_event"}}}))
    end

    def close : Nil
      @server.close
    end

    private def register(socket : HTTP::WebSocket) : Nil
      @mutex.synchronize do
        @connections += 1
        @sockets << socket
      end
    end

    private def on_client_frame(message : String, socket : HTTP::WebSocket) : Nil
      @mutex.synchronize { @frames << message }
      parsed = JSON.parse(message)
      cmd = parsed["cmd"]?.try(&.as_s?) || ""
      req_id = parsed["headers"]?.try(&.["req_id"]?).try(&.as_s?) || ""
      errcode = case cmd
                when "aibot_respond_msg" then @reply_errcode
                when "aibot_send_msg"    then @send_errcode
                else                          0
                end
      ack(socket, req_id, errcode)
    rescue JSON::ParseException
      # 非法帧不 ack：适配器按超时处理。
    end

    private def ack(socket : HTTP::WebSocket, req_id : String, errcode : Int32) : Nil
      frame = JSON.build do |json|
        json.object do
          json.field "headers" do
            json.object do
              json.field "req_id", req_id
              json.field "errcode", errcode
            end
          end
          json.field "errcode", errcode
          json.field "errmsg", errcode.zero? ? "ok" : "fail"
        end
      end
      @mutex.synchronize { socket.send(frame) }
    end
  end

  describe "wecom AIBot long connection (#233)" do
    it "重连退避 5s 起、翻倍、60s 封顶" do
      span = 5.seconds
      sequence = [span]
      6.times do
        span = Channels::Wecom::AibotLongconnAdapter.next_backoff(span, 60.seconds)
        sequence << span
      end
      sequence.should eq([5.seconds, 10.seconds, 20.seconds, 40.seconds, 60.seconds, 60.seconds, 60.seconds])
    end

    it "帧协议：subscribe 带 bot_id/secret，reply 透传 req_id，parse 解出回调字段" do
      subscribe = JSON.parse(Channels::Wecom::AibotProtocol.subscribe("sub_1", "corp-bot", "s3cret"))
      subscribe["cmd"].should eq("aibot_subscribe")
      subscribe["body"]["bot_id"].should eq("corp-bot")
      subscribe["body"]["secret"].should eq("s3cret")

      reply = JSON.parse(Channels::Wecom::AibotProtocol.reply("cb-1", "pong"))
      reply["cmd"].should eq("aibot_respond_msg")
      reply["headers"]["req_id"].should eq("cb-1")
      reply["body"]["markdown"]["content"].should eq("pong")

      frame = Channels::Wecom::AibotProtocol.parse(
        %({"cmd":"aibot_msg_callback","headers":{"req_id":"cb-1"},"body":{"msgid":"m-1","chatid":"chat-1","from":{"userid":"u-1"},"text":{"content":"hello"}}}))
      frame.cmd.should eq("aibot_msg_callback")
      frame.chatid.should eq("chat-1")
      frame.userid.should eq("u-1")
      frame.content.should eq("hello")
    end

    it "认证、入总线、msgid 重连不重放" do
      dir = File.join(Dir.tempdir, "aibot-dedupe-") + Random::Secure.hex(4)
      server = AibotMockServer.new
      bus = Platform::Bus::Bus.new
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      account = Platform::Config::WecomAccount.from_yaml("id: corp-bot\nmode: aibot-longconn\ncredentials: { corpid: corp-bot, aibot_secret: s3cret }\n")
      adapter = Channels::Wecom::AibotLongconnAdapter.new(account, bus, store,
        url: server.url, heartbeat_interval: 30.seconds, ack_timeout: 2.seconds)
      begin
        adapter.start
        wait_until(5.seconds) { adapter.health == "online" }.should be_true
        server.frames_with("aibot_subscribe").size.should eq(1)
        server.frames_with("aibot_subscribe").first.should contain(%("bot_id":"corp-bot"))

        server.push_callback(msgid: "m-1", chatid: "chat-1", content: "hello")
        event = bus.receive?(5.seconds)
        event.should be_a(Platform::Bus::InboundMessage)
        message = event.as(Platform::Bus::InboundMessage)
        message.account_id.should eq("corp-bot")
        message.peer.should eq("chat-1")
        message.content.should eq("hello")
        # 来源上下文：chatid 在 = 群聊，作者 userid 带出
        message.source.try(&.conversation_type).should eq("group")
        message.source.try(&.sender_id).should eq("u-1")
        message.conversation_target.conversation_id.should eq("chat-1")
        message.conversation_target.sender_id.should eq("u-1")
        message.conversation_target.thread_id.should be_nil

        # 单聊（无 chatid，peer 即作者）：会话形态 p2p
        server.push(%({"cmd":"aibot_msg_callback","headers":{"req_id":"cb-2"},"body":{"msgid":"m-2","from":{"userid":"u-2"},"msgtype":"text","text":{"content":"dm hello"}}}))
        direct = bus.receive?(5.seconds).as(Platform::Bus::InboundMessage)
        direct.peer.should eq("u-2")
        direct.source.try(&.conversation_type).should eq("p2p")
        direct.source.try(&.sender_id).should eq("u-2")
        direct.conversation_target.conversation_id.should eq("u-2")
        direct.conversation_target.thread_id.should be_nil

        # 同一 msgid 重投（重连后的服务端重放）：不再入总线。
        server.push_callback(msgid: "m-1", chatid: "chat-1", content: "hello")
        bus.receive?(500.milliseconds).should be_nil
      ensure
        adapter.stop
        server.close
      end
    end

    it "回复透传最近回调 req_id，errcode≠0 转 typed error" do
      dir = File.join(Dir.tempdir, "aibot-reply-") + Random::Secure.hex(4)
      server = AibotMockServer.new
      bus = Platform::Bus::Bus.new
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      account = Platform::Config::WecomAccount.from_yaml("id: corp-bot\nmode: aibot-longconn\ncredentials: { corpid: corp-bot, aibot_secret: s3cret }\n")
      adapter = Channels::Wecom::AibotLongconnAdapter.new(account, bus, store,
        url: server.url, heartbeat_interval: 30.seconds, ack_timeout: 2.seconds)
      begin
        adapter.start
        wait_until(5.seconds) { adapter.health == "online" }.should be_true
        server.push_callback(msgid: "m-2", chatid: "chat-9", content: "ping?")
        bus.receive?(5.seconds).should_not be_nil

        result = adapter.send("chat-9", "pong")
        result.ok?.should be_true
        reply_frames = server.frames_with("aibot_respond_msg")
        reply_frames.size.should eq(1)
        reply_frames.first.should contain(%("req_id":"cb-1"))

        server.reply_errcode = 40001
        server.push_callback(msgid: "m-3", chatid: "chat-9", content: "again")
        bus.receive?(5.seconds).should_not be_nil
        failed = adapter.send("chat-9", "pong")
        failed.ok?.should be_false
        failed.error.to_s.should contain("errcode=40001")
      ensure
        adapter.stop
        server.close
      end
    end

    it "被踢下线后不重连" do
      dir = File.join(Dir.tempdir, "aibot-kicked-") + Random::Secure.hex(4)
      server = AibotMockServer.new
      bus = Platform::Bus::Bus.new
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      account = Platform::Config::WecomAccount.from_yaml("id: corp-bot\nmode: aibot-longconn\ncredentials: { corpid: corp-bot, aibot_secret: s3cret }\n")
      adapter = Channels::Wecom::AibotLongconnAdapter.new(account, bus, store,
        url: server.url, heartbeat_interval: 30.seconds, ack_timeout: 2.seconds,
        initial_backoff: 50.milliseconds, max_backoff: 100.milliseconds)
      begin
        adapter.start
        wait_until(5.seconds) { adapter.health == "online" }.should be_true
        server.push_kicked
        wait_until(5.seconds) { adapter.health == "kicked" }.should be_true
        sleep 300.milliseconds
        server.connections.should eq(1)
      ensure
        adapter.stop
        server.close
      end
    end

    # M8.7-WP3 #822：扫码新写路径给 bot_id；旧的 corpid 仅作回退。
    it "bot_id 凭据优先，缺失时回落 corpid" do
      dir = File.join(Dir.tempdir, "aibot-botid-") + Random::Secure.hex(4)
      server = AibotMockServer.new
      bus = Platform::Bus::Bus.new
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      account = Platform::Config::WecomAccount.from_yaml("id: bot-a\nmode: aibot-longconn\ncredentials: { bot_id: new-bot, corpid: legacy-corp, aibot_secret: s1 }\n")
      adapter = Channels::Wecom::AibotLongconnAdapter.new(account, bus, store,
        url: server.url, heartbeat_interval: 30.seconds, ack_timeout: 2.seconds)
      begin
        adapter.start
        wait_until(5.seconds) { adapter.health == "online" }.should be_true
        frame = server.frames_with("aibot_subscribe").first
        frame.should contain(%("bot_id":"new-bot"))
        frame.should_not contain("legacy-corp")
      ensure
        adapter.stop
        server.close
      end
    end
  end

  def self.wait_until(timeout : Time::Span, &block : -> Bool) : Bool
    deadline = Time.instant + timeout
    while Time.instant < deadline
      return true if block.call
      sleep 10.milliseconds
    end
    block.call
  end
end
