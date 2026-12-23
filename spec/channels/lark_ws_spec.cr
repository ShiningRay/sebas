# 飞书 WS 长连接（M8.1-WP4 #234）：protobuf 帧编解码、ping/pong、事件入总线与
# event_id 排重、两账号不串扰、出站 tenant token 头与请求体、230020/429 退避。
require "spec"
require "http"
require "json"
require "random/secure"
require "file_utils"
require "../../src/channels/lark/ws_longconn"
require "../../src/channels/lark/outbound"
require "../../src/platform/store/store"
require "../../src/platform/bus/bus"
require "../../src/platform/config/schema"

module Sebas
  # mock WS 服务端：记录二进制帧，spec 主动推帧。
  class LarkMockWsServer
    getter binary_frames = [] of Bytes
    getter connections = 0

    @port : Int32
    @mutex = Mutex.new
    @sockets = [] of HTTP::WebSocket
    @server : HTTP::Server

    def initialize
      @mutex = Mutex.new
      @sockets = [] of HTTP::WebSocket
      @server = HTTP::Server.new([HTTP::WebSocketHandler.new do |socket, _ctx|
        @mutex.synchronize do
          @connections += 1
          @sockets << socket
        end
        socket.on_binary { |bytes| @mutex.synchronize { @binary_frames << bytes } }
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

    def push(bytes : Bytes) : Nil
      @mutex.synchronize { @sockets.dup }.each(&.send(bytes))
    end

    def close : Nil
      @server.close
    end
  end

  # mock HTTP 服务端：按预设响应队列返回 im/v1/messages。
  class LarkMockHttpServer
    getter requests = [] of {String, String, String}
    @responses = [] of {Int32, String}
    @mutex = Mutex.new

    @server : HTTP::Server
    getter url : String

    def initialize
      @server = HTTP::Server.new do |ctx|
        body = ctx.request.body.try(&.gets_to_end) || ""
        # resource = path?query：receive_id_type 在查询串上，path 不含
        @mutex.synchronize { @requests << {ctx.request.headers["Authorization"]? || "", body, ctx.request.resource} }
        status, payload = @mutex.synchronize do
          @responses.empty? ? {200, %({"code":0,"data":{"message_id":"om-1"}})} : @responses.shift
        end
        ctx.response.status_code = status
        ctx.response.content_type = "application/json"
        ctx.response.print payload
      end
      address = @server.bind_tcp("127.0.0.1", 0)
      @url = "http://127.0.0.1:#{address.port}"
      spawn do
        @server.listen
      rescue
      end
    end

    def queue(status : Int32, payload : String) : Nil
      @mutex.synchronize { @responses << {status, payload} }
    end

    def requests_snapshot : Array({String, String, String})
      @mutex.synchronize { @requests.dup }
    end

    def close : Nil
      @server.close
    end
  end

  def self.wait_until(timeout : Time::Span, &block : -> Bool) : Bool
    deadline = Time.instant + timeout
    while Time.instant < deadline
      return true if block.call
      sleep 20.milliseconds
    end
    false
  end

  def self.lark_account(id : String, platform : String) : Platform::Config::LarkAccount
    Platform::Config::LarkAccount.from_yaml(
      "id: #{id}\nplatform: #{platform}\nreceive: ws-longconn\n" \
      "credentials: { app_id: app-#{id}, app_secret: secret-#{id} }\n")
  end

  # chat_type 给出时写进 message（来源上下文用例）；nil = 事件未带该字段。
  def self.lark_event(event_id : String, content : String, chat_type : String? = nil, omit_chat_id : Bool = false) : Bytes
    chat = chat_type ? %("chat_type":"#{chat_type}",) : ""
    chat_id = chat_type == "p2p" ? "oc-dm" : "oc-1"
    id_field = omit_chat_id ? "" : %("chat_id":"#{chat_id}",)
    payload = %({"schema":"2.0","header":{"event_id":"#{event_id}","event_type":"im.message.receive_v1"},"event":{"sender":{"sender_id":{"open_id":"ou-1"}},"message":{#{chat}#{id_field}"content":"#{content}","message_id":"om-#{event_id}"}}})
    frame = Channels::Lark::Pbbp2::Frame.new
    frame.seq_id = 1_u64
    frame.service = 0
    frame.method = 1
    frame.add_header("type", "event")
    frame.payload = payload.to_slice
    Channels::Lark::Pbbp2.encode(frame)
  end

  def self.ping_frame : Bytes
    frame = Channels::Lark::Pbbp2::Frame.new
    frame.seq_id = 7_u64
    frame.method = 0
    frame.add_header("type", "ping")
    Channels::Lark::Pbbp2.encode(frame)
  end

  describe "lark ws long connection (#234)" do
    it "protobuf 帧编解码 roundtrip：header/payload/method 保真" do
      frame = Channels::Lark::Pbbp2::Frame.new
      frame.seq_id = 42_u64
      frame.log_id = 1_u64
      frame.method = 1
      frame.add_header("type", "event")
      frame.add_header("sum", "1")
      frame.payload = %({"a":1}).to_slice

      decoded = Channels::Lark::Pbbp2.decode(Channels::Lark::Pbbp2.encode(frame))
      decoded.seq_id.should eq(42_u64)
      decoded.method.should eq(1)
      decoded.header("type").should eq("event")
      decoded.header("sum").should eq("1")
      String.new(decoded.payload).should eq(%({"a":1}))
    end

    it "handle_frame：ping 回 pong、event 回执并排重" do
      dir = File.join(Dir.tempdir, "lark-ws-") + Random::Secure.hex(4)
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      bus = Platform::Bus::Bus.new
      adapter = Channels::Lark::LarkWsAdapter.new(lark_account("fs-1", "feishu.cn"), bus, store)

      pong = adapter.handle_frame(Channels::Lark::Pbbp2.decode(ping_frame)).as(Channels::Lark::Pbbp2::Frame)
      pong.header("type").should eq("pong")
      pong.seq_id.should eq(7_u64)

      event = Channels::Lark::Pbbp2.decode(lark_event("ev-1", "hello", chat_type: "p2p"))
      reply = adapter.handle_frame(event).as(Channels::Lark::Pbbp2::Frame)
      reply.header("biz_rt").should_not be_nil
      String.new(reply.payload).should eq(%({"code":200}))

      message = bus.receive?(2.seconds).as(Platform::Bus::InboundMessage)
      message.account_id.should eq("fs-1")
      message.peer.should eq("ou-1")
      message.content.should eq("hello")

      # 同一 event_id 重投：不再入总线。
      adapter.handle_frame(Channels::Lark::Pbbp2.decode(lark_event("ev-1", "hello", chat_type: "p2p")))
      bus.receive?(500.milliseconds).should be_nil
    end

    it "入站事件区分群聊目的地与作者，单聊沿用 open_id，缺类型留 unknown" do
      dir = File.join(Dir.tempdir, "lark-ws-source-") + Random::Secure.hex(4)
      store = Platform::Store::Store.new(File.join(dir, "sebas.db"))
      bus = Platform::Bus::Bus.new
      adapter = Channels::Lark::LarkWsAdapter.new(lark_account("fs-1", "feishu.cn"), bus, store)

      adapter.handle_frame(Channels::Lark::Pbbp2.decode(lark_event("ev-g", "hello group", chat_type: "group")))
      grouped = bus.receive?(2.seconds).as(Platform::Bus::InboundMessage)
      grouped.peer.should eq("oc-1")
      grouped.source.try(&.conversation_type).should eq("group")
      grouped.source.try(&.sender_id).should eq("ou-1")
      grouped.conversation_target.conversation_id.should eq("oc-1")
      grouped.conversation_target.sender_id.should eq("ou-1")
      grouped.source.try(&.subject).should be_nil

      adapter.handle_frame(Channels::Lark::Pbbp2.decode(lark_event("ev-p", "hello dm", chat_type: "p2p")))
      direct = bus.receive?(2.seconds).as(Platform::Bus::InboundMessage)
      direct.peer.should eq("ou-1")
      direct.source.try(&.conversation_type).should eq("p2p")

      # 事件未带 chat_type：chat_id 仍是目的地，类型不猜，留 unknown
      adapter.handle_frame(Channels::Lark::Pbbp2.decode(lark_event("ev-n", "hello")))
      plain = bus.receive?(2.seconds).as(Platform::Bus::InboundMessage)
      plain.peer.should eq("oc-1")
      plain.source.should eq(Platform::Bus::SourceContext.new(conversation_type: "unknown", sender_id: "ou-1"))

      # 群聊事件缺 chat_id：没有可靠目的地，不拿作者 open_id 冒充群会话。
      adapter.handle_frame(Channels::Lark::Pbbp2.decode(lark_event("ev-missing", "no target", chat_type: "group", omit_chat_id: true)))
      bus.receive?(300.milliseconds).should be_nil
      store.close
    end

    it "两账号（feishu/larksuite）事件不串扰，重复 event_id 不二投" do
      dir = File.join(Dir.tempdir, "lark-ws-two-") + Random::Secure.hex(4)
      bus = Platform::Bus::Bus.new
      store_a = Platform::Store::Store.new(File.join(dir, "a.db"))
      store_b = Platform::Store::Store.new(File.join(dir, "b.db"))
      server_a = LarkMockWsServer.new
      server_b = LarkMockWsServer.new
      adapter_a = Channels::Lark::LarkWsAdapter.new(lark_account("fs-1", "feishu.cn"), bus, store_a,
        url: server_a.url, ping_interval: 30.seconds)
      adapter_b = Channels::Lark::LarkWsAdapter.new(lark_account("ls-2", "larksuite.com"), bus, store_b,
        url: server_b.url, ping_interval: 30.seconds)
      begin
        adapter_a.start
        adapter_b.start
        wait_until(5.seconds) { adapter_a.health == "online" && adapter_b.health == "online" }.should be_true

        server_a.push(lark_event("ev-a", "from-a"))
        message = bus.receive?(5.seconds).as(Platform::Bus::InboundMessage)
        message.account_id.should eq("fs-1")
        message.content.should eq("from-a")

        server_b.push(lark_event("ev-b", "from-b"))
        other = bus.receive?(5.seconds).as(Platform::Bus::InboundMessage)
        other.account_id.should eq("ls-2")
        other.content.should eq("from-b")

        # 重复 event_id 不二投。
        server_a.push(lark_event("ev-a", "from-a"))
        bus.receive?(500.milliseconds).should be_nil

        # 回执帧已回写（event + 心跳）。
        wait_until(5.seconds) { !server_a.binary_frames.empty? }.should be_true
      ensure
        adapter_a.stop
        adapter_b.stop
        server_a.close
        server_b.close
      end
    end

    it "出站：Bearer tenant token 头、receive_id/msg_type/text 请求体" do
      server = LarkMockHttpServer.new
      provider = Channels::Common::StaticTokenProvider.new("t-123")
      outbound = Channels::Lark::LarkOutbound.new(server.url, provider)
      begin
        result = outbound.send("fs-1", "chat-9", "hello")
        result.ok?.should be_true
        result.message_id.should eq("om-1")
        request = server.requests_snapshot.first
        request[0].should eq("Bearer t-123")
        body = JSON.parse(request[1])
        body["receive_id"].should eq("chat-9")
        body["msg_type"].should eq("text")
        body["content"].should eq(%({"text":"hello"}))
      ensure
        server.close
      end
    end

    it "receive_id_type 按 peer 前缀推导：ou_→open_id、oc_→chat_id（230001 回归闸）" do
      server = LarkMockHttpServer.new
      provider = Channels::Common::StaticTokenProvider.new("t-id")
      outbound = Channels::Lark::LarkOutbound.new(server.url, provider)
      begin
        # 扫码建号的绑定 peer 是扫码人 open_id（ou_ 前缀），DM 全走 open_id
        outbound.send("fs-id", "ou_scan", "hi").ok?.should be_true
        outbound.send("fs-id", "oc_room", "hi").ok?.should be_true
        paths = server.requests_snapshot.last(2).map { |entry| entry[2] }
        paths[0].should contain("receive_id_type=open_id")
        paths[1].should contain("receive_id_type=chat_id")
        bodies = server.requests_snapshot.last(2).map { |entry| JSON.parse(entry[1]) }
        bodies[0]["receive_id"].should eq("ou_scan")
        bodies[1]["receive_id"].should eq("oc_room")
      ensure
        server.close
      end
    end

    it "出站：230020 退避重试后成功；429 达上限返回 typed error" do
      server = LarkMockHttpServer.new
      provider = Channels::Common::StaticTokenProvider.new("t-456")
      outbound = Channels::Lark::LarkOutbound.new(server.url, provider, max_attempts: 3,
        sleep_fn: ->(_span : Time::Span) { })
      begin
        server.queue(200, %({"code":230020,"msg":"rate limited"}))
        server.queue(200, %({"code":230020,"msg":"rate limited"}))
        result = outbound.send("fs-2", "chat-1", "hi")
        result.ok?.should be_true
        server.requests_snapshot.size.should eq(3)

        server.queue(429, %({"code":99991400,"msg":"too many requests"}))
        server.queue(429, %({"code":99991400,"msg":"too many requests"}))
        server.queue(429, %({"code":99991400,"msg":"too many requests"}))
        failed = outbound.send("fs-3", "chat-2", "hi")
        failed.ok?.should be_false
        failed.error.to_s.should contain("rate limited")
      ensure
        server.close
      end
    end

    it "限流桶：同 (account, peer) 5 次/秒，第 6 次等待窗口" do
      limiter = Channels::Lark::LarkRateLimiter.new(limit: 5, window: 300.milliseconds)
      5.times { limiter.reserve("lark:a:peer") }
      started = Time.instant
      limiter.reserve("lark:a:peer")
      (Time.instant - started).should be >= 200.milliseconds
    end
  end
end
