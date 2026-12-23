# spec-external-ok: 本地回环 WebSocket 替身验证 QQ WSS 握手/心跳/Resume，全部零外网。
require "spec"
require "json"
require "http"
require "../../src/channels/qqbot/gateway"

alias QqWsNS = Sebas::Channels::Qqbot

# 本地 QQ Gateway 替身：收到 Hello 自动下发，按客户端 op 回 READY/RESUMED/ACK。
class QqWsMockServer
  @mutex = Mutex.new
  @sockets = [] of HTTP::WebSocket
  @identifies = [] of JSON::Any
  @resumes = [] of JSON::Any
  @heartbeats = [] of JSON::Any
  @server : HTTP::Server
  @port : Int32

  def initialize(@heartbeat_ms : Int32 = 10_000, @auto_ack : Bool = true,
                 @reject_resume : Bool = false)
    @server = HTTP::Server.new([HTTP::WebSocketHandler.new do |socket, _ctx|
      @mutex.synchronize { @sockets << socket }
      socket.on_message { |raw| on_client_message(raw, socket) }
      send_to(socket, hello_json)
    end])
    @port = @server.bind_tcp("127.0.0.1", 0).port
    spawn do
      @server.listen
    rescue
    end
  end

  def url : String
    "ws://127.0.0.1:#{@port}/websocket"
  end

  def identifies : Array(JSON::Any)
    @mutex.synchronize { @identifies.dup }
  end

  def resumes : Array(JSON::Any)
    @mutex.synchronize { @resumes.dup }
  end

  def heartbeats : Array(JSON::Any)
    @mutex.synchronize { @heartbeats.dup }
  end

  def push(raw : String) : Nil
    sockets = @mutex.synchronize { @sockets.dup }
    sockets.each { |socket| send_to(socket, raw) }
  end

  def close : Nil
    sockets = @mutex.synchronize { @sockets.dup }
    sockets.each do |socket|
      socket.close
    rescue
    end
    @server.close
  end

  private def hello_json : String
    JSON.build do |json|
      json.object do
        json.field "op", 10
        json.field "d" do
          json.object { json.field "heartbeat_interval", @heartbeat_ms }
        end
      end
    end
  end

  private def ready_json : String
    %({"op":0,"s":1,"t":"READY","d":{"version":1,"session_id":"sess-live","user":{"id":"bot-1","username":"sebas","bot":true},"shard":[0,1]}})
  end

  private def on_client_message(raw : String, socket : HTTP::WebSocket) : Nil
    frame = JSON.parse(raw)
    op = frame["op"]?.try(&.as_i?)
    @mutex.synchronize do
      case op
      when 2 then @identifies << frame
      when 6 then @resumes << frame
      when 1 then @heartbeats << frame
      end
    end
    case op
    when 2
      send_to(socket, ready_json)
    when 6
      if @reject_resume
        send_to(socket, %({"op":9,"d":false}))
      else
        send_to(socket, %({"op":0,"s":10,"t":"RESUMED","d":""}))
      end
    when 1
      send_to(socket, %({"op":11})) if @auto_ack
    end
  rescue JSON::ParseException
    nil
  end

  private def send_to(socket : HTTP::WebSocket, raw : String) : Nil
    @mutex.synchronize { socket.send(raw) }
  rescue
    nil
  end
end

private def qq_ws_wait_until(timeout : Time::Span, &block : -> Bool) : Bool
  deadline = Time.instant + timeout
  while Time.instant < deadline
    return true if block.call
    sleep 10.milliseconds
  end
  false
end

private def qq_ws_next(transport : QqWsNS::Transport::HttpWsTransport,
                       timeout : Time::Span = 3.seconds) : {JSON::Any, Int64}?
  results = Channel({JSON::Any, Int64}?).new(1)
  spawn { results.send(transport.next_dispatch) }
  select
  when value = results.receive
    value
  when timeout(timeout)
    raise "timed out waiting for QQ ws dispatch"
  end
end

private def qq_ws_transport : QqWsNS::Transport::HttpWsTransport
  QqWsNS::Transport::HttpWsTransport.new(allowed_hosts: ["127.0.0.1"], allow_insecure: true)
end

describe QqWsNS::Transport::HttpWsTransport do
  it "Hello→Identify（QQBot token）→READY；心跳带 seq 并 ACK；Dispatch 逐帧入队" do
    server = QqWsMockServer.new(heartbeat_ms: 150)
    transport = qq_ws_transport
    begin
      session, seq, heartbeat_s = transport.connect_and_identify(
        server.url, "tok_1", QqWsNS::INTENTS_GROUP_AND_C2C, nil, 0_i64)
      session.should eq("sess-live")
      seq.should eq(1_i64)
      heartbeat_s.should eq(1)

      identify = server.identifies.first
      identify["op"].as_i.should eq(2)
      identify["d"]["token"].as_s.should eq("QQBot tok_1")
      identify["d"]["intents"].as_i64.should eq(QqWsNS::INTENTS_GROUP_AND_C2C)
      identify["d"]["shard"].as_a.map(&.as_i).should eq([0, 1])

      qq_ws_wait_until(3.seconds) { !server.heartbeats.empty? }.should be_true
      server.heartbeats.first["d"].as_i64.should eq(1_i64)

      server.push(%({"op":0,"s":2,"id":"evt-2","t":"C2C_MESSAGE_CREATE","d":{"id":"m-1","author":{"user_openid":"ou_x"},"content":"hello"}}))
      frame = qq_ws_next(transport)
      frame.should_not be_nil
      if frame
        payload, s = frame
        payload["t"].as_s.should eq("C2C_MESSAGE_CREATE")
        s.should eq(2_i64)
      end

      # 服务端 op7 Reconnect：保留 session，关闭连接唤醒 next_dispatch。
      server.push(%({"op":7}))
      qq_ws_next(transport).should be_nil
      transport.session_invalidated?.should be_false
    ensure
      transport.close
      server.close
    end
  end

  it "有持久化 session 时发 op6 Resume（token/session_id/seq），RESUMED 后仍可用" do
    server = QqWsMockServer.new
    transport = qq_ws_transport
    begin
      session, seq, _heartbeat_s = transport.connect_and_identify(
        server.url, "tok_2", QqWsNS::INTENTS_GROUP_AND_C2C, "sess-old", 9_i64)
      session.should eq("sess-old")
      seq.should eq(10_i64)
      resumes = server.resumes
      resumes.size.should eq(1)
      resume = resumes.first
      resume["op"].as_i.should eq(6)
      resume["d"]["token"].as_s.should eq("QQBot tok_2")
      resume["d"]["session_id"].as_s.should eq("sess-old")
      resume["d"]["seq"].as_i64.should eq(9_i64)
      transport.session_invalidated?.should be_false
    ensure
      transport.close
      server.close
    end
  end

  it "Resume 被 op9 Invalid Session 拒绝时抛 WsSessionInvalidError 并标记失效" do
    server = QqWsMockServer.new(reject_resume: true)
    transport = qq_ws_transport
    begin
      expect_raises(QqWsNS::Transport::WsSessionInvalidError) do
        transport.connect_and_identify(server.url, "tok_3",
          QqWsNS::INTENTS_GROUP_AND_C2C, "sess-old", 5_i64)
      end
      transport.session_invalidated?.should be_true
      server.resumes.size.should eq(1)
    ensure
      transport.close
      server.close
    end
  end

  it "心跳无 ACK 时主动断开并给 4008（可重试）" do
    server = QqWsMockServer.new(heartbeat_ms: 150, auto_ack: false)
    transport = qq_ws_transport
    begin
      transport.connect_and_identify(server.url, "tok_4",
        QqWsNS::INTENTS_GROUP_AND_C2C, nil, 0_i64)
      qq_ws_next(transport, 5.seconds).should be_nil
      transport.last_close_code.should eq(4008)
    ensure
      transport.close
      server.close
    end
  end

  it "close 可唤醒阻塞中的 next_dispatch；拒绝非白名单 WSS 主机" do
    server = QqWsMockServer.new
    transport = qq_ws_transport
    begin
      transport.connect_and_identify(server.url, "tok_5",
        QqWsNS::INTENTS_GROUP_AND_C2C, nil, 0_i64)
      spawn do
        sleep 50.milliseconds
        transport.close
      end
      qq_ws_next(transport, 2.seconds).should be_nil

      expect_raises(QqWsNS::Transport::WsError) do
        QqWsNS::Transport::HttpWsTransport.new.connect_and_identify(
          "wss://evil.example/websocket", "tok", 0_i64, nil, 0_i64)
      end
    ensure
      transport.close
      server.close
    end
  end
end
