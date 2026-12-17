require "http"
require "json"
require "../common/rate_limiter"
require "../../log"

# Slack Web API 出站（M8.1-WP5 #141）：只承载 chat.postMessage 一个方法。
#
# 契约（提案 §5.7）：
# - 限流逐方法+逐渠道：`(account_id, method, channel)` Tier 2 ~1 msg/s，
#   与 Slack 官方 web-api tier 2 口径一致（tier 3 chat.postMessage 允许
#   ~1/s 每渠道，突发 1）；用仓库 Common::RateLimiter 单桶 rate=1 burst=1；
# - 429 读 `Retry-After` 后重试一次，仍失败按错误返回（不无限重试）；
# - 双 token 与 refresh 不在此处：本类只收 bot token，token 生命周期由
#   keyring 与 gateway 装配负责（无 refresh 流）。
module Sebas
  module Channels
    module Slack
      class SlackApiError < ::Exception
        getter status : Int32
        getter code : String?

        def initialize(message : String, @status : Int32 = 0, @code : String? = nil)
          super(message)
        end
      end

      class SlackWebApi
        Log = Sebas::Log.for("channels.slack.web_api")

        DEFAULT_BASE = "https://slack.com/api"

        # tier 2 每渠道 ~1 msg/s（聊天消息 tier 3 亦为 1/s 每渠道）
        CHANNEL_RATE = 1.0

        def initialize(@account_id : String, @bot_token : String,
                       @base_url : String = DEFAULT_BASE,
                       @channel_rate : Float64 = CHANNEL_RATE)
          @limiter = Common::RateLimiter.new(@channel_rate, 1)
        end

        # 只读限流快照（M8.8-WP2 #847，accounts.status）：按本账号过滤，
        # 查询不消耗令牌。
        def limiter_snapshot : Common::LimitSnapshot
          @limiter.snapshot(@account_id)
        end

        # 发送文本消息，返回消息 ts。thread_ts 非空时作为线程回复。
        def post_message(channel : String, text : String, thread_ts : String? = nil) : String
          form = {"channel" => channel, "text" => text}
          form["thread_ts"] = thread_ts if thread_ts
          attempt = 0
          loop do
            unless @limiter.acquire(@account_id, channel, 10.seconds)
              raise SlackApiError.new("slack channel rate limit wait timeout")
            end
            response = HTTP::Client.post("#{@base_url}/chat.postMessage",
              headers: HTTP::Headers{"Authorization" => "Bearer #{@bot_token}",
                                     "Content-Type"  => "application/x-www-form-urlencoded"},
              form: form)
            if response.status_code == 429
              attempt += 1
              raise SlackApiError.new("slack rate limited (429)", 429) if attempt > 1
              retry_after = response.headers["Retry-After"]?.try(&.to_i?) || 1
              @limiter.cool_down(@account_id, channel, (retry_after + 1).seconds)
              next
            end
            payload = JSON.parse(response.body)
            unless response.status_code == 200 && payload["ok"]?.try(&.as_bool?)
              raise SlackApiError.new("slack chat.postMessage failed: #{payload["error"]? || response.status_code}",
                response.status_code, payload["error"]?.try(&.as_s?))
            end
            return payload["ts"].to_s
          end
        end
      end
    end
  end
end
