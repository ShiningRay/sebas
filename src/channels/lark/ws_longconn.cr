require "json"
require "random/secure"
require "../../platform/bus/bus"
require "../../platform/store/store"
require "../base"
require "./outbound"

# 飞书/Lark WS 长连接（M8.1-WP4 #234）。
#
# 协议按官方 Go SDK（larksuite/oapi-sdk-go v3_main `ws/`）逐帧核对（2026-12-12）：
#   - 建连前 POST `{domain}/callback/ws/endpoint`，body `{AppID, AppSecret}`，
#     响应 `data.URL`（wss）+ `data.ClientConfig.PingInterval`（秒，缺省 120）；
#   - 二进制帧为 protobuf `pbbp2.Frame`：SeqID=1/LogID=2/service=3/method=4/
#     headers=5(repeated key=1,value=2)/payload_encoding=6/payload_type=7/
#     payload=8/LogIDNew=9；method 0=control、1=data；
#   - 控制帧 `headers.type=ping` → 回 `type=pong`；数据帧 `headers.type=event`
#     → payload 为事件 JSON，处理完回同帧（headers 追加 biz_rt，payload
#     `{"code":200}`）；
#   - 事件 `header.event_id` 排重，入总线即回执（3 秒约束，业务异步）。
#
# 安全：只连 endpoint 下发的 wss 地址；不跟随重定向；不记录 app_secret。
module Sebas
  module Channels
    module Lark
      # 帧级协议错误（解码失败/未握手/连接关闭），消息不含 secret。
      class WsFrameError < ::Exception; end

      # protobuf 线格式最小实现（仅本协议用到的 varint / length-delimited）。
      module Pbbp2
        record Header, key : String, value : String

        class Frame
          property seq_id : UInt64 = 0_u64
          property log_id : UInt64 = 0_u64
          property service : Int32 = 0
          property method : Int32 = 0
          property headers : Array(Header) = [] of Header
          property payload_encoding : String = ""
          property payload_type : String = ""
          property payload : Bytes = Bytes.empty
          property log_id_new : String = ""

          def header(key : String) : String?
            headers.find { |header| header.key == key }.try(&.value)
          end

          def add_header(key : String, value : String) : Nil
            headers << Header.new(key, value)
          end
        end

        def self.encode(frame : Frame) : Bytes
          io = IO::Memory.new
          write_varint_field(io, 1, frame.seq_id)
          write_varint_field(io, 2, frame.log_id)
          write_varint_field(io, 3, frame.service.to_u64)
          write_varint_field(io, 4, frame.method.to_u64)
          frame.headers.each do |header|
            nested = IO::Memory.new
            write_string_field(nested, 1, header.key)
            write_string_field(nested, 2, header.value)
            write_length_delimited(io, 5, nested.to_slice)
          end
          write_string_field(io, 6, frame.payload_encoding) unless frame.payload_encoding.empty?
          write_string_field(io, 7, frame.payload_type) unless frame.payload_type.empty?
          write_length_delimited(io, 8, frame.payload) unless frame.payload.empty?
          write_string_field(io, 9, frame.log_id_new) unless frame.log_id_new.empty?
          io.to_slice
        end

        # 解码：未知字段按 wire type 跳过；缺 service/method 视为协议错误。
        # ameba:disable Metrics/CyclomaticComplexity — protobuf 字段闭集，每个字段一个分支
        def self.decode(bytes : Bytes) : Frame
          frame = Frame.new
          io = IO::Memory.new(bytes)
          has_service = false
          has_method = false
          until io.pos >= bytes.size
            tag = read_varint(io)
            field = (tag >> 3).to_i
            wire = (tag & 0x7).to_i
            case {field, wire}
            when {1, 0} then frame.seq_id = read_varint(io)
            when {2, 0} then frame.log_id = read_varint(io)
            when {3, 0}
              frame.service = read_varint(io).to_i32
              has_service = true
            when {4, 0}
              frame.method = read_varint(io).to_i32
              has_method = true
            when {5, 2}
              header = decode_header(read_bytes(io))
              frame.headers << header
            when {6, 2} then frame.payload_encoding = String.new(read_bytes(io))
            when {7, 2} then frame.payload_type = String.new(read_bytes(io))
            when {8, 2} then frame.payload = read_bytes(io)
            when {9, 2} then frame.log_id_new = String.new(read_bytes(io))
            else
              skip_field(io, wire)
            end
          end
          raise WsFrameError.new("frame missing service") unless has_service
          raise WsFrameError.new("frame missing method") unless has_method
          frame
        end

        private def self.decode_header(bytes : Bytes) : Header
          key = ""
          value = ""
          io = IO::Memory.new(bytes)
          until io.pos >= bytes.size
            tag = read_varint(io)
            field = (tag >> 3).to_i
            wire = (tag & 0x7).to_i
            if wire != 2
              skip_field(io, wire)
              next
            end
            text = String.new(read_bytes(io))
            case field
            when 1 then key = text
            when 2 then value = text
            end
          end
          Header.new(key, value)
        end

        private def self.write_varint_field(io : IO, field : Int, value : UInt64) : Nil
          io.write_byte((field << 3).to_u8)
          write_varint(io, value)
        end

        private def self.write_string_field(io : IO, field : Int, value : String) : Nil
          write_length_delimited(io, field, value.to_slice)
        end

        private def self.write_length_delimited(io : IO, field : Int, bytes : Bytes) : Nil
          io.write_byte(((field << 3) | 2).to_u8)
          write_varint(io, bytes.size.to_u64)
          io.write(bytes)
        end

        private def self.write_varint(io : IO, value : UInt64) : Nil
          v = value
          while v >= 0x80
            io.write_byte(((v & 0x7f) | 0x80).to_u8)
            v >>= 7
          end
          io.write_byte(v.to_u8)
        end

        private def self.read_varint(io : IO) : UInt64
          value = 0_u64
          shift = 0
          loop do
            byte = io.read_byte || raise WsFrameError.new("unexpected end of frame")
            value |= (byte & 0x7f).to_u64 << shift
            return value if byte < 0x80
            shift += 7
            raise WsFrameError.new("varint overflow") if shift >= 64
          end
        end

        private def self.read_bytes(io : IO) : Bytes
          size = read_varint(io).to_i
          raise WsFrameError.new("negative length") if size < 0
          bytes = Bytes.new(size)
          io.read_fully(bytes)
          bytes
        rescue IO::EOFError
          raise WsFrameError.new("unexpected end of frame")
        end

        private def self.skip_field(io : IO, wire : Int) : Nil
          case wire
          when 0 then read_varint(io)
          when 1 then io.skip(8)
          when 2 then io.skip(read_varint(io).to_i)
          when 5 then io.skip(4)
          else
            raise WsFrameError.new("unsupported wire type #{wire}")
          end
        rescue IO::EOFError
          raise WsFrameError.new("unexpected end of frame")
        end
      end

      # 建连参数：账号 platform 决定 base_url（feishu.cn / larksuite.com 账号体系独立）。
      module WsEndpoint
        record Config, url : String, ping_interval : ::Time::Span, reconnect_interval : ::Time::Span,
          reconnect_count : Int32

        def self.domain_for(platform : String) : String
          platform == "larksuite.com" ? "https://open.larksuite.com" : "https://open.feishu.cn"
        end

        def self.fetch(domain : String, app_id : String, app_secret : String) : Config
          resp = HTTP::Client.post("#{domain.rstrip('/')}/callback/ws/endpoint",
            headers: HTTP::Headers{"Content-Type" => "application/json", "locale" => "zh"},
            body: {AppID: app_id, AppSecret: app_secret}.to_json)
          raise WsFrameError.new("ws endpoint http #{resp.status_code}") unless resp.success?
          body = JSON.parse(resp.body)
          code = body["code"]?.try(&.as_i?) || -1
          raise WsFrameError.new("ws endpoint code=#{code} msg=#{body["msg"]?}") unless code.zero?
          data = body["data"]?
          url = data.try(&.["URL"]?).try(&.as_s?) || ""
          raise WsFrameError.new("ws endpoint missing URL") if url.empty?
          client = data.try(&.["ClientConfig"]?)
          ping = client.try(&.["PingInterval"]?).try(&.as_i?) || 120
          reconnect = client.try(&.["ReconnectInterval"]?).try(&.as_i?) || 5
          count = client.try(&.["ReconnectCount"]?).try(&.as_i?) || 0
          Config.new(url, ping.seconds, reconnect.seconds, count)
        end
      end

      # WS 长连接适配器：建连 → 收帧 → 排重入总线 → 回执；断线退避重连。
      # endpoint 每次重连重新取（URL 带实例信息，不能缓存复用）。
      class LarkWsAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.lark.ws")

        getter health : String = "offline"

        def initialize(@account : ::Sebas::Platform::Config::LarkAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       @domain : String? = nil,
                       url : String? = nil,
                       @outbound : LarkOutbound? = nil,
                       @ping_interval : ::Time::Span = 120.seconds,
                       @initial_backoff : ::Time::Span = 5.seconds,
                       @max_backoff : ::Time::Span = 60.seconds,
                       http_base : String? = nil)
          super("lark", @account.id)
          @fixed_url = url
          @running = Atomic(Bool).new(false)
          @socket = nil.as(HTTP::WebSocket?)
          @socket_mutex = Mutex.new
          @write_mutex = Mutex.new
          @http_base = http_base || WsEndpoint.domain_for(@account.platform)
        end

        def credential_fingerprint : String
          Digest::SHA256.hexdigest("#{@account.platform}:#{@account.credentials["app_id"]?}")
        end

        def start : Nil
          return if @running.swap(true)
          spawn(name: "sebas-lark-ws-#{@account.id}") { run_loop }
        end

        def stop : Nil
          @running.set(false)
          close_socket
          @health = "stopped"
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          outbound = @outbound
          return SendResult.error("lark outbound not configured (account=#{@account.id})") if outbound.nil?
          outbound.send(@account.id, peer, content)
        end

        # 只读内省（M8.8-WP2 #847，accounts.status）：透传出站 token/限流快照；
        # 未注入出站时 token 报 not_applicable（无刷新流）、限流为 nil。
        def token_snapshot : Common::TokenSnapshot
          @outbound.try(&.token_provider).try(&.snapshot) ||
            Common::TokenSnapshot.new("not_applicable", nil)
        end

        def rate_limit_snapshot : Common::LimitSnapshot?
          @outbound.try(&.limiter.snapshot(@account_id))
        end

        # 退避序列：5s 起、封顶 60s（与企微 AIBot 同口径）。
        def self.next_backoff(current : ::Time::Span, max : ::Time::Span) : ::Time::Span
          {current * 2, max}.min
        end

        # 处理一帧（纯函数便于 spec）：返回需要回写的帧（nil 表示无需回写）。
        def handle_frame(frame : Pbbp2::Frame) : Pbbp2::Frame?
          case frame.method
          when 0
            return unless frame.header("type") == "ping"
            pong = Pbbp2::Frame.new
            pong.seq_id = frame.seq_id
            pong.log_id = frame.log_id
            pong.service = frame.service
            pong.method = 0
            pong.add_header("type", "pong")
            pong
          when 1
            return unless frame.header("type") == "event"
            payload = JSON.parse(String.new(frame.payload))
            dispatch_event(payload)
            frame.add_header("biz_rt", "0")
            frame.payload = %({"code":200}).to_slice
            frame
          end
        rescue JSON::ParseException
          Log.warn { "lark ws event payload invalid (account=#{@account.id})" }
          nil
        end

        private def run_loop : Nil
          backoff = @initial_backoff
          while @running.get
            begin
              connect_and_serve
              backoff = @initial_backoff
            rescue ex : ::Exception
              Log.warn { "lark ws disconnected (account=#{@account.id}): #{ex.message}; retry in #{backoff}" }
              close_socket
              break unless @running.get
              sleep backoff
              backoff = LarkWsAdapter.next_backoff(backoff, @max_backoff)
            ensure
              @health = "offline" if @running.get
            end
          end
        end

        private def connect_and_serve : Nil
          @health = "connecting"
          url = @fixed_url || WsEndpoint.fetch(@http_base, app_id, app_secret).url
          socket = HTTP::WebSocket.new(url)
          socket.on_binary { |bytes| on_frame(bytes) }
          socket.on_close { |_code, _reason| @health = "offline" }
          @socket_mutex.synchronize { @socket = socket }
          reader_done = Channel(Nil).new(1)
          spawn(name: "sebas-lark-ws-reader-#{@account.id}") do
            socket.run
          rescue ex : ::Exception
            Log.warn { "lark ws reader closed (account=#{@account.id}): #{ex.message}" }
          ensure
            reader_done.send(nil)
          end
          @health = "online"
          spawn(name: "sebas-lark-ws-ping-#{@account.id}") { heartbeat(socket) }
          reader_done.receive
          raise WsFrameError.new("connection closed") if @running.get
        end

        private def on_frame(bytes : Bytes) : Nil
          frame = Pbbp2.decode(bytes)
          reply = handle_frame(frame)
          write_frame(reply) if reply
        rescue ex : WsFrameError
          Log.warn { "lark ws frame invalid (account=#{@account.id}): #{ex.message}" }
        end

        private def heartbeat(socket : HTTP::WebSocket) : Nil
          while @running.get
            sleep @ping_interval
            break unless @running.get
            ping = Pbbp2::Frame.new
            ping.seq_id = rand(UInt64)
            ping.service = 0
            ping.method = 0
            ping.add_header("type", "ping")
            write_frame(ping)
          end
        rescue ex : ::Exception
          Log.warn { "lark ws ping stopped (account=#{@account.id}): #{ex.message}" }
        end

        private def write_frame(frame : Pbbp2::Frame) : Nil
          socket = current_socket
          return if socket.nil?
          bytes = Pbbp2.encode(frame)
          @write_mutex.synchronize { socket.send(bytes) }
        rescue ex : ::Exception
          Log.warn { "lark ws write failed (account=#{@account.id}): #{ex.message}" }
        end

        private def current_socket : HTTP::WebSocket?
          @socket_mutex.synchronize { @socket }
        end

        private def close_socket : Nil
          socket = @socket_mutex.synchronize do
            current = @socket
            @socket = nil
            current
          end
          socket.try(&.close)
        rescue ex : ::Exception
          Log.warn { "lark ws close failed (account=#{@account.id}): #{ex.message}" }
        end

        # 事件排重 + 入总线（3 秒约束：先排重写 memo，再 publish 即返回）。
        private def dispatch_event(payload : JSON::Any) : Nil
          event_id = payload.dig?("header", "event_id").try(&.as_s?) || ""
          unless event_id.empty?
            dedup_key = "lark:event:#{@account.id}:#{event_id}"
            return if @store.memo_get(dedup_key) == "seen"
            @store.memo_put(dedup_key, "seen")
          end
          sender_id = payload.dig?("event", "sender", "sender_id", "open_id").try(&.as_s?) || ""
          content = payload.dig?("event", "message", "content").try(&.as_s?) || ""
          event_type = payload.dig?("header", "event_type").try(&.as_s?) || ""
          raw_chat_type = payload.dig?("event", "message", "chat_type").try(&.as_s?)
          conversation_type = ::Sebas::Platform::Bus::ConversationTarget.normalize_conversation_type(raw_chat_type)
          chat_id = payload.dig?("event", "message", "chat_id").try(&.as_s?) || ""
          # 私聊沿用 ou_<open_id> 键；群聊目的地必须是平台给出的 chat_id，
          # 缺失时不能拿发送者冒充群目标。
          conversation_id = case conversation_type
                            when "p2p"   then sender_id
                            when "group" then chat_id
                            else              chat_id
                            end
          return if conversation_id.empty?
          message_id = payload.dig?("event", "message", "message_id").try(&.as_s?)
          target = ::Sebas::Platform::Bus::ConversationTarget.new(
            channel_type: "lark",
            account_id: @account.id,
            conversation_type: conversation_type,
            conversation_id: conversation_id,
            sender_id: sender_id,
            message_id: message_id,
          )
          @bus.publish(target.to_inbound(
            event_id: "lark:#{@account.id}:#{event_id.empty? ? "#{event_type}:#{::Time.utc.to_unix_ms}" : event_id}",
            content: content,
          ))
        end

        private def app_id : String
          @account.credentials["app_id"]? || ""
        end

        private def app_secret : String
          @account.credentials["app_secret"]? || ""
        end
      end
    end
  end
end
