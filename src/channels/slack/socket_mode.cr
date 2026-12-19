require "http"
require "json"
require "../../platform/bus/bus"
require "../../platform/store/store"
require "../../log"
require "./web_api"

# Slack Socket Mode 收信（M8.1-WP5 #141）。
#
# 协议（官方 socket-mode 文档，2026-12-12 核对）：
# - `POST {base}/apps.connections.open`（Bearer app-level token xapp-）→
#   `{"ok": true, "url": "wss://wss-primary.slack.com/link/..."}`；
# - WSS 收 JSON：`{"type":"events_api","envelope_id":"...","payload":{...}}`；
#   需按 envelope_id 回 ACK（`{"envelope_id":"..."}`），3 秒内未 ACK 会被重投；
# - `{"type":"hello"}` 建连成功；`{"type":"disconnect"}` 主动断开（重启连接）；
# - 事件体在 `payload.event`：`type="message"` 且无 `subtype`/`bot_id` 才是用户消息。
#
# 落库-ACK-入总线三步（提案 §5.7）：先 `slack_events` 落库 → 再 ACK →
# 再入总线 → 消费者侧置 dispatched。启动扫描未投递行重投，覆盖
# 「ACK 后进程被杀」窗口（验收含 kill -9 fault injection）。
module Sebas
  module Channels
    module Slack
      class SocketModeError < ::Exception; end

      # 传送层抽象：真实实现为 HTTP::WebSocket；spec 用假实现注入 envelope。
      abstract class SocketTransport
        abstract def on_message(&block : String -> Nil) : Nil
        abstract def run : Nil
        abstract def ack(envelope_id : String) : Nil
        abstract def close : Nil
      end

      # 真实 WSS 传送层（严格按 URL 连接：HTTP::WebSocket.new(url) 只接受 ws/wss）；
      # 单连接同步读；断线由上层重连。
      class WebSocketTransport < SocketTransport
        def initialize(@url : String)
          @ws = ::HTTP::WebSocket.new(@url)
        end

        def on_message(&block : String -> Nil) : Nil
          @ws.on_message { |message| block.call(message) }
        end

        def run : Nil
          @ws.run
        end

        def ack(envelope_id : String) : Nil
          @ws.send(JSON.build { |json| json.object { json.field "envelope_id", envelope_id } })
        end

        def close : Nil
          @ws.close
        rescue
        end
      end

      # 传送层工厂：虚方法 open，spec 以子类注入假传送层（避免 Proc 字面量
      # 返回具体子类导致的类型推断问题）。
      class TransportFactory
        def open(url : String) : SocketTransport
          WebSocketTransport.new(url)
        end
      end

      class SocketModeClient
        Log = Sebas::Log.for("channels.slack.socket_mode")

        getter health : String = "offline"

        def initialize(@account_id : String, @app_token : String,
                       @store : ::Sebas::Platform::Store::Store,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @api_base : String = "https://slack.com/api",
                       @factory : TransportFactory = TransportFactory.new)
        end

        # 建连地址：apps.connections.open（app-level token）。
        def connect_url : String
          response = HTTP::Client.post("#{@api_base}/apps.connections.open",
            headers: HTTP::Headers{"Authorization" => "Bearer #{@app_token}"})
          payload = JSON.parse(response.body)
          ok = payload["ok"]?.try(&.as_bool?) || false
          url = payload["url"]?.try(&.as_s?)
          raise SocketModeError.new("apps.connections.open failed: #{payload["error"]? || response.status_code}") unless ok && url
          # 安全：只连服务端下发的 wss 地址，不接受任意 http/明文。
          raise SocketModeError.new("refusing non-wss url") unless url.starts_with?("wss://")
          url
        end

        # 运行循环：恢复扫描 → 建连 → 读 → 断线退避重连，直到 running=false。
        def run(running : Atomic(Bool), scan_interval : ::Time::Span = 60.seconds,
                backoff : ::Time::Span = 5.seconds) : Nil
          while running.get
            recover_pending
            transport = @factory.open(connect_url)
            begin
              transport.on_message { |raw| handle_envelope(transport, raw) }
              @health = "online"
              transport.run
            rescue ex : ::Exception
              @health = "degraded"
              Log.warn(exception: ex) { "slack socket mode disconnected (account=#{@account_id})" }
            ensure
              transport.close
            end
            break unless running.get
            sleep backoff
          end
          @health = "offline"
        end

        # 单条 envelope 处理（spec 可直接调用）。
        def handle_envelope(transport : SocketTransport, raw : String) : Nil
          envelope = JSON.parse(raw)
          case envelope["type"]?.try(&.as_s?)
          when "hello"
            @health = "online"
          when "disconnect"
            @health = "degraded"
          when "events_api"
            handle_events_api(transport, envelope, raw)
          end
        rescue ex : ::JSON::ParseException
          Log.warn { "slack envelope parse failed (account=#{@account_id}): #{ex.message}" }
        end

        private def handle_events_api(transport : SocketTransport, envelope : JSON::Any, raw : String) : Nil
          envelope_id = envelope["envelope_id"]?.try(&.as_s?) || ""
          payload = envelope["payload"]?
          event = payload.try(&.["event"]?)
          event_type = event.try(&.["type"]?).try(&.as_s?)
          # 先落库（Step 1），ACK 只能在其后（Step 2）
          if event_type == "message" && !ignored_message?(event)
            event_id = payload.try(&.["event_id"]?).try(&.as_s?) ||
                       event.try(&.["client_msg_id"]?).try(&.as_s?) ||
                       "#{event.try(&.["channel"]?)}:#{event.try(&.["ts"]?)}"
            channel = event.try(&.["channel"]?).try(&.as_s?) || ""
            ts = event.try(&.["ts"]?).try(&.as_s?)
            user = event.try(&.["user"]?).try(&.as_s?)
            text = event.try(&.["text"]?).try(&.as_s?) || ""
            team_id = envelope["team_id"]?.try(&.as_s?) || payload.try(&.["team_id"]?).try(&.as_s?)
            @store.persist_slack_event(event_id, @account_id, team_id, channel, ts, user, text, raw)
            if !envelope_id.empty?
              transport.ack(envelope_id)
            end
            dispatch_pending_event(event_id)
          elsif !envelope_id.empty?
            # 非消息事件（mention/reaction 等）也按协议 ACK，避免服务端重投
            transport.ack(envelope_id)
          end
        end

        private def ignored_message?(event : JSON::Any?) : Bool
          return true unless event
          return true if event["subtype"]? && event["subtype"]?.try(&.as_s?) != ""
          return true if event["bot_id"]?
          false
        end

        # 来源上下文：作者与单聊 / 频道区分——events_api 消息体不带频道类型，
        # 按频道 ID 前缀判：D 一对一、C 频道、G 多人（私聊群 / 私有频道）。
        private def inbound_source(row : ::Sebas::Platform::Store::SlackStoreMethods::SlackEventRow) : ::Sebas::Platform::Bus::SourceContext
          chat_type = case row.channel[0]?
                      when 'D' then "p2p"
                      when 'C' then "channel"
                      when 'G' then "group"
                      end
          ::Sebas::Platform::Bus::SourceContext.new(chat_type: chat_type, sender: row.user)
        end

        # Step 3：入总线并置 dispatched（幂等：已投递则跳过）。
        private def dispatch_pending_event(event_id : String) : Nil
          return if @store.slack_event_dispatched?(event_id)
          row = @store.pending_slack_events(account_id: @account_id, limit: 1000).find { |candidate| candidate.event_id == event_id }
          return unless row
          @bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
            event_id: row.event_id, channel_type: "slack", account_id: @account_id,
            peer: row.channel, content: row.text,
            message_id: row.ts, team_id: row.team_id, ts: row.ts, source: inbound_source(row)))
          @store.mark_slack_event_dispatched(event_id)
        end

        # 启动恢复：重投所有未投递事件（ACK 后进程被杀窗口）。
        def recover_pending : Nil
          loop do
            rows = @store.pending_slack_events(account_id: @account_id, limit: 100)
            break if rows.empty?
            rows.each do |row|
              next if @store.slack_event_dispatched?(row.event_id)
              @bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
                event_id: row.event_id, channel_type: "slack", account_id: @account_id,
                peer: row.channel, content: row.text,
                message_id: row.ts, team_id: row.team_id, ts: row.ts, source: inbound_source(row)))
              @store.mark_slack_event_dispatched(row.event_id)
            end
            break if rows.size < 100
          end
        end
      end
    end
  end
end
