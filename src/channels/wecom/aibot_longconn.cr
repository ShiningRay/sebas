require "digest/sha1"
require "json"
require "random/secure"
require "../../platform/bus/bus"
require "../../platform/store/store"
require "../base"

# 企微 AIBot 长连接（M8.1-WP3 #233）：WSS 客户端 + 协议帧编解码。
#
# 协议按官方 Node SDK 源码核对（2026-12-12）：
#   - 认证 aibot_subscribe {headers:{req_id}, body:{bot_id, secret}}
#   - 心跳 ping（默认 30s），pong 对应 ack 帧 req_id 前缀 ping_*
#   - 推送 aibot_msg_callback，事件 aibot_event_callback（disconnected_event = 被新连接踢下线）
#   - 回复 aibot_respond_msg（headers.req_id 透传原始回调 req_id）
#   - 主动发送 aibot_send_msg（body.chatid）
# 断线重连退避 5s→60s（契约口径，SDK 的 1s→30s 不采用）；被踢下线不重连。
# msgid 排重复用回调形态的 memo 键 `wecom:msgid:<account>:<msgid>`，两形态共享去重面。
module Sebas
  module Channels
    module Wecom
      DEFAULT_AIBOT_WS_URL = "wss://openws.work.weixin.qq.com"

      # AIBot 帧级错误：errcode 非 0 或回执超时；消息只含 errcode 与账号 id，不含 secret。
      class AibotError < ::Exception
        getter errcode : Int32

        def initialize(@errcode : Int32, message : String)
          super(message)
        end
      end

      # 协议帧编解码（纯函数，spec 可直接断言帧形状）。
      module AibotProtocol
        record Frame, cmd : String, req_id : String, errcode : Int32,
          msgid : String, chatid : String?, userid : String?, content : String,
          eventtype : String?

        def self.subscribe(req_id : String, bot_id : String, secret : String) : String
          JSON.build do |json|
            json.object do
              json.field "cmd", "aibot_subscribe"
              json.field "headers" do
                json.object { json.field "req_id", req_id }
              end
              json.field "body" do
                json.object do
                  json.field "bot_id", bot_id
                  json.field "secret", secret
                end
              end
            end
          end
        end

        def self.ping(req_id : String) : String
          JSON.build do |json|
            json.object do
              json.field "cmd", "ping"
              json.field "headers" do
                json.object { json.field "req_id", req_id }
              end
            end
          end
        end

        # 回复帧：req_id 透传原始回调，body 按 markdown 发送。
        def self.reply(req_id : String, content : String) : String
          JSON.build do |json|
            json.object do
              json.field "cmd", "aibot_respond_msg"
              json.field "headers" do
                json.object { json.field "req_id", req_id }
              end
              json.field "body" { markdown_body(json, content) }
            end
          end
        end

        def self.send_msg(req_id : String, chatid : String, content : String) : String
          JSON.build do |json|
            json.object do
              json.field "cmd", "aibot_send_msg"
              json.field "headers" do
                json.object { json.field "req_id", req_id }
              end
              json.field "body" { markdown_body(json, content, chatid) }
            end
          end
        end

        private def self.markdown_body(json : JSON::Builder, content : String, chatid : String? = nil) : Nil
          json.object do
            json.field "chatid", chatid if chatid
            json.field "msgtype", "markdown"
            json.field "markdown" do
              json.object { json.field "content", content }
            end
          end
        end

        def self.parse(raw : String) : Frame
          parsed = JSON.parse(raw)
          cmd = parsed["cmd"]?.try(&.as_s?) || ""
          headers = parsed["headers"]?
          body = parsed["body"]?
          errcode = headers.try(&.["errcode"]?).try(&.as_i?) || body.try(&.["errcode"]?).try(&.as_i?) || 0
          event = body.try(&.["event"]?)
          Frame.new(
            cmd: cmd,
            req_id: headers.try(&.["req_id"]?).try(&.as_s?) || "",
            errcode: errcode,
            msgid: body.try(&.["msgid"]?).try(&.as_s?) || "",
            chatid: body.try(&.["chatid"]?).try(&.as_s?),
            userid: body.try(&.["from"]?).try(&.["userid"]?).try(&.as_s?),
            content: body.try(&.["text"]?).try(&.["content"]?).try(&.as_s?) || "",
            eventtype: event.try(&.["eventtype"]?).try(&.as_s?)
          )
        rescue JSON::ParseException
          Frame.new("", "", 0, "", nil, nil, "", nil)
        end
      end

      class AibotLongconnAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.wecom.aibot")

        getter health : String = "offline"
        getter ws_url : String

        # 注入参数：spec 用毫秒级时序；生产默认按契约（30s 心跳、5s→60s 退避）。
        def initialize(@account : ::Sebas::Platform::Config::WecomAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       url : String? = nil,
                       @heartbeat_interval : ::Time::Span = 30.seconds,
                       @ack_timeout : ::Time::Span = 5.seconds,
                       @initial_backoff : ::Time::Span = 5.seconds,
                       @max_backoff : ::Time::Span = 60.seconds)
          super("wecom", @account.id)
          @ws_url = url || DEFAULT_AIBOT_WS_URL
          @running = Atomic(Bool).new(false)
          @kicked = false
          @socket = nil.as(HTTP::WebSocket?)
          @socket_mutex = Mutex.new
          @ack_mutex = Mutex.new
          @write_mutex = Mutex.new
          @ack_waiters = Hash(String, Channel(Int32)).new
          @reply_req = Hash(String, String).new
          @reply_req_at = Hash(String, ::Time::Instant).new
          @ping_acked = true
        end

        def credential_fingerprint : String
          Digest::SHA1.hexdigest("#{@account.id}:#{bot_id}")
        end

        def start : Nil
          return if @running.swap(true)
          spawn(name: "sebas-wecom-aibot-#{@account.id}") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          close_socket
          @health = "stopped"
        end

        # 主动发送：优先回复最近一次回调（req_id 透传），否则按 chatid 主动发送。
        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          socket = current_socket
          return SendResult.error("wecom aibot offline (account=#{@account.id})") if socket.nil?
          req_id = "msg_#{Random::Secure.hex(8)}"
          reply_req = take_reply_req(peer)
          frame = reply_req ? AibotProtocol.reply(reply_req, content) : AibotProtocol.send_msg(req_id, peer, content)
          acked_req = reply_req || req_id
          begin
            errcode = send_and_wait(socket, frame, acked_req)
            raise AibotError.new(errcode, "errcode=#{errcode}") unless errcode.zero?
            record_event("send", true)
            SendResult.success(acked_req)
          rescue ex : AibotError
            Log.error { "aibot send failed (account=#{@account.id}, errcode=#{ex.errcode})" }
            record_event("send", false, "wecom aibot errcode=#{ex.errcode}")
            SendResult.error("wecom aibot errcode=#{ex.errcode} (account=#{@account.id})")
          rescue ex : ::Exception
            Log.error(exception: ex) { "aibot send error (account=#{@account.id})" }
            record_event("send", false, "wecom aibot send failed")
            SendResult.error("wecom aibot send failed (account=#{@account.id})")
          end
        end

        # ---- 连接主循环（重连退避 5s→60s；被踢/停止不重连）----

        # 退避序列（契约：5s 起、封顶 60s）：纯函数，spec 直接断言，不必真等。
        def self.next_backoff(current : ::Time::Span, max : ::Time::Span) : ::Time::Span
          {current * 2, max}.min
        end

        private def run_loop : Nil
          backoff = @initial_backoff
          while @running.get && !@kicked
            begin
              connect_and_serve
              backoff = @initial_backoff
            rescue ex : ::Exception
              Log.warn { "aibot connection failed (account=#{@account.id}): #{ex.message}; retry in #{backoff}" }
              close_socket
              break if !@running.get || @kicked
              sleep backoff
              backoff = AibotLongconnAdapter.next_backoff(backoff, @max_backoff)
            ensure
              @health = "offline" if !@kicked && @running.get
            end
          end
          @health = "kicked" if @kicked
        end

        private def connect_and_serve : Nil
          @health = "connecting"
          socket = HTTP::WebSocket.new(@ws_url)
          socket.on_message { |message| on_message(message) }
          socket.on_close { |_code, _reason| @health = "offline" }
          @socket_mutex.synchronize { @socket = socket }
          reader_done = Channel(Nil).new(1)
          spawn(name: "sebas-wecom-aibot-reader-#{@account.id}") do
            socket.run
          rescue ex : ::Exception
            Log.warn { "aibot reader closed (account=#{@account.id}): #{ex.message}" }
          ensure
            reader_done.send(nil)
          end
          subscribe = "aibot_subscribe_#{Random::Secure.hex(6)}"
          frame = AibotProtocol.subscribe(subscribe, bot_id, secret)
          code = send_and_wait(socket, frame, subscribe)
          raise AibotError.new(code, "subscribe rejected") unless code.zero?
          @health = "online"
          spawn(name: "sebas-wecom-aibot-ping-#{@account.id}") { heartbeat(socket) }
          reader_done.receive
          raise AibotError.new(-1, "connection closed") if !@kicked && @running.get
        end

        private def heartbeat(socket : HTTP::WebSocket) : Nil
          while @running.get && !@kicked
            req = "ping_#{Random::Secure.hex(6)}"
            @ping_acked = false
            begin
              send_raw(socket, AibotProtocol.ping(req))
            rescue
              return
            end
            sleep @heartbeat_interval
            next if !@running.get || @kicked
            unless @ping_acked
              Log.warn { "aibot heartbeat missed (account=#{@account.id})" }
              close_socket
              return
            end
          end
        end

        private def on_message(raw : String) : Nil
          frame = AibotProtocol.parse(raw)
          if frame.cmd == "aibot_event_callback" && frame.eventtype == "disconnected_event"
            @kicked = true
            Log.warn { "aibot kicked offline (account=#{@account.id}); not reconnecting" }
            close_socket
            return
          end
          if !frame.req_id.empty?
            complete_ack(frame.req_id, frame.errcode)
            @ping_acked = true if frame.req_id.starts_with?("ping_")
          end
          return unless frame.cmd == "aibot_msg_callback"
          dispatch_inbound(frame)
        end

        private def dispatch_inbound(frame : AibotProtocol::Frame) : Nil
          msg_id = frame.msgid
          if !msg_id.empty?
            key = "wecom:msgid:#{@account.id}:#{msg_id}"
            return if @store.memo_get(key) == "seen"
            @store.memo_put(key, "seen")
          end
          chat_id = frame.chatid.presence
          user_id = frame.userid.presence
          peer = chat_id || user_id
          return unless peer
          remember_reply_req(peer, frame.req_id)
          target = ::Sebas::Platform::Bus::ConversationTarget.new(
            channel_type: "wecom",
            account_id: @account.id,
            conversation_type: chat_id ? "group" : "p2p",
            conversation_id: peer,
            sender_id: user_id,
            message_id: msg_id.empty? ? nil : msg_id,
          )
          @bus.publish(target.to_inbound(
            event_id: "wecom:#{@account.id}:#{msg_id}",
            content: frame.content,
          ))
          @health = "online"
        end

        # ---- 帧发送与回执等待 ----

        private def send_and_wait(socket : HTTP::WebSocket, frame : String, req_id : String) : Int32
          waiter = Channel(Int32).new(1)
          @ack_mutex.synchronize { @ack_waiters[req_id] = waiter }
          begin
            send_raw(socket, frame)
            select
            when code = waiter.receive
              code
            when timeout(@ack_timeout)
              raise AibotError.new(-1, "ack timeout (req_id=#{req_id})")
            end
          ensure
            @ack_mutex.synchronize { @ack_waiters.delete(req_id) }
          end
        end

        private def send_raw(socket : HTTP::WebSocket, frame : String) : Nil
          @write_mutex.synchronize { socket.send(frame) }
        end

        private def complete_ack(req_id : String, errcode : Int32) : Nil
          waiter = @ack_mutex.synchronize { @ack_waiters[req_id]? }
          waiter.try(&.send(errcode))
        end

        private def remember_reply_req(peer : String, req_id : String) : Nil
          return if req_id.empty?
          @ack_mutex.synchronize do
            @reply_req[peer] = req_id
            @reply_req_at[peer] = ::Time.instant
          end
        end

        private def take_reply_req(peer : String) : String?
          @ack_mutex.synchronize do
            req = @reply_req.delete(peer)
            at = @reply_req_at.delete(peer)
            return if req.nil?
            return if at && ::Time.instant - at > 5.minutes
            req
          end
        end

        private def current_socket : HTTP::WebSocket?
          @socket_mutex.synchronize { @socket }
        end

        private def close_socket : Nil
          socket = @socket_mutex.synchronize do
            s = @socket
            @socket = nil
            s
          end
          socket.try(&.close)
        rescue ::Exception
          nil
        end

        private def bot_id : String
          @account.credentials["bot_id"]?.try(&.presence) ||
            @account.credentials["corpid"]?.try(&.presence) ||
            @account.id
        end

        private def secret : String
          @account.credentials["aibot_secret"]? || ""
        end
      end
    end
  end
end
