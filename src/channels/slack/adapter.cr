require "../../platform/config/schema"
require "../../platform/store/store"
require "../../platform/bus/bus"
require "../base"
require "./markdown"
require "./socket_mode"
require "./web_api"

# Slack 渠道适配器（M8.1-WP5 #141）：Socket Mode 收信 + Web API 出站。
# fiber-per-account（§5.1）；每账号一条 WSS 连接（Socket Mode 单 app 单连接）。
#
# 出站限流在 SlackWebApi 内按 `(account, method, channel)` 1 msg/s 单桶；
# 入站幂等与恢复在 SocketModeClient/store（slack_events）中完成。
module Sebas
  module Channels
    module Slack
      class SlackChannelAdapter < ChannelAdapter
        Log = Sebas::Log.for("channels.slack")

        # chat.postMessage 文本上限 40000 字符；留余量按 39000 字符切分
        # （按 UTF-8 字符计，Slack 上限是字符数不是字节数）。
        TEXT_LIMIT = 39_000

        getter health : String = "offline"

        @bot_token : String
        @app_token : String

        def initialize(account : Platform::Config::SlackAccount,
                       @bus : ::Sebas::Platform::Bus::Bus,
                       @store : ::Sebas::Platform::Store::Store,
                       @api_base : String = "https://slack.com/api",
                       @factory : TransportFactory = TransportFactory.new,
                       web_api : SlackWebApi? = nil)
          super("slack", account.id)
          @account = account
          @bot_token = account.credentials["bot_token"]?.to_s
          @app_token = account.credentials["app_token"]?.to_s
          @api = web_api || SlackWebApi.new(account.id, @bot_token, @api_base)
          @socket = SocketModeClient.new(account.id, @app_token, @store, @bus, @api_base, @factory)
          @running = Atomic(Bool).new(false)
        end

        # 启动收信循环（幂等防御重复 start）：先做恢复扫描再建连，覆盖
        # 「ACK 后进程被杀」窗口（在 SocketModeClient#run 内先扫后连）。
        def start : Nil
          return if @running.swap(true)
          @store.ensure_slack_account(@account.id)
          spawn(name: "sebas-account:slack:#{@account.id}") do
            @socket.run(@running)
          rescue ex : ::Exception
            @health = "degraded"
            Log.error(exception: ex) { "slack socket mode loop crashed (account=#{@account.id})" }
          end
          @health = "online"
        end

        def stop : Nil
          @running.set(false)
        end

        def send(peer : String, content : String, idempotency_key : String? = nil) : SendResult
          markdown = Markdown.to_mrkdwn(content)
          ts : String? = nil
          chunks(markdown).each do |chunk|
            ts = @api.post_message(peer, chunk)
          end
          Log.info { "slack sent (account=#{@account.id}, channel=#{peer}, key=#{idempotency_key || "none"})" }
          record_event("send", true)
          SendResult.success(ts)
        rescue ex : SlackApiError
          Log.error { "slack send failed: #{ex.message}" }
          record_event("send", false, ex.code ? "slack api error: #{ex.code}" : "slack api error")
          SendResult.error(ex.message || ex.class.to_s)
        end

        # 限流只读快照（M8.8-WP2 #847）：chat.postMessage 单桶（rate=burst=1）。
        def rate_limit_snapshot : Common::LimitSnapshot?
          @api.limiter_snapshot
        end

        private def chunks(text : String) : Array(String)
          return [text] if text.size <= TEXT_LIMIT
          text.each_char.each_slice(TEXT_LIMIT).map(&.join).to_a
        end

        # 供 spec 观测内部状态机
        def socket : SocketModeClient
          @socket
        end
      end
    end
  end
end
