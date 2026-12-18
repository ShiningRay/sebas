require "http/client"
require "json"
require "../base"
require "../common/token_provider"

# 飞书/Lark 出站（M8.1-WP4 #234）：`im/v1/messages` + 命名空间 token bucket
# （`(account_id, chat_id)` 5 次/秒）+ `230020`（频控）退避。
#
# 口径（§5.6）：tenant_access_token 由 `LarkTokenProvider` 提供（缓存 + 临期刷
# 新），请求失败 429/230020 退避后重试，其余错误码转 typed SendResult.error；
# 绝不把 app_secret 或 token 写进错误文本。
module Sebas
  module Channels
    module Lark
      # 频控错误（230020/429）：退避重试用尽后由适配器转 typed error。
      class LarkRateLimited < ::Exception; end

      # 令牌桶：按 (account_id, chat_id) 记最近 1 秒成功发送时间戳。
      class LarkRateLimiter
        def initialize(@limit : Int32 = 5, @window : ::Time::Span = 1.second,
                       @clock : -> ::Time::Instant = -> { ::Time.instant })
          @mutex = Mutex.new
          @sent = Hash(String, Array(::Time::Instant)).new
        end

        # 等到窗口内配额可用；返回等待时长（0 表示立即放行）。
        def reserve(key : String) : ::Time::Span
          loop do
            wait = @mutex.synchronize do
              now = @clock.call
              times = (@sent[key] ||= [] of ::Time::Instant)
              times.reject! { |time| now - time >= @window }
              if times.size < @limit
                times << now
                ::Time::Span.zero
              else
                @window - (now - times.first)
              end
            end
            return wait if wait <= ::Time::Span.zero
            sleep wait
          end
        end

        # 只读快照（M8.8-WP2 #847）：窗口计数折算成 tokens（不 prune、不记账，
        # 查询不消耗配额）；窗口满时 cooling_until 取最老一次发送滑出窗口的时刻。
        def snapshot(account_id : String) : Common::LimitSnapshot
          now = @clock.call
          prefix = "lark:#{account_id}:"
          @mutex.synchronize do
            buckets = @sent.compact_map do |key, times|
              next unless key.starts_with?(prefix)
              recent = times.count { |time| now - time < @window }
              next if recent.zero? # 窗口外残键不当成已建桶
              tokens = (@limit - recent).to_f
              oldest_recent = times.find { |time| now - time < @window }
              cooling_until = recent >= @limit && oldest_recent ? Time.utc + (@window - (now - oldest_recent)) : nil
              Common::BucketSnapshot.new(key[prefix.size..], tokens, cooling_until)
            end
            rate = @limit.to_f / @window.total_seconds
            Common::LimitSnapshot.new(rate, @limit, buckets)
          end
        end
      end

      class LarkOutbound
        Log = Sebas::Log.for("channels.lark.outbound")

        getter base_url : String

        # 内省（accounts.status，M8.8-WP2 #847）：token 与限流器只读暴露。
        getter token_provider : Common::TokenProvider?
        getter limiter : LarkRateLimiter

        # `sleep_fn` 供 spec 注入，避免真等退避。
        def initialize(@base_url : String, @provider : Common::TokenProvider? = nil,
                       @limiter : LarkRateLimiter = LarkRateLimiter.new,
                       @max_attempts : Int32 = 3,
                       @sleep_fn : Proc(::Time::Span, Nil) = ->(span : ::Time::Span) { sleep span })
          @base_url = @base_url.rstrip('/')
        end

        # receive_id_type 按 peer 前缀推导：oc_=chat_id、ou_=open_id、on_=union_id。
        # 扫码建号的访问绑定 peer 是扫码人 open_id，DM 全走 ou_——写死 chat_id
        # 会被飞书以 230001 拒收（2026-12-18 真机实证）。其余前缀维持 chat_id
        # 兼容既有配置。
        private def receive_id_type(peer : String) : String
          case peer
          when .starts_with?("oc_") then "chat_id"
          when .starts_with?("ou_") then "open_id"
          when .starts_with?("on_") then "union_id"
          else                           "chat_id"
          end
        end

        def send(account_id : String, peer : String, content : String) : SendResult
          provider = @provider
          return SendResult.error("lark outbound not configured (account=#{account_id})") if provider.nil?
          @limiter.reserve("lark:#{account_id}:#{peer}")
          attempt = 0
          backoff = 1.second
          loop do
            attempt += 1
            begin
              token = provider.token
              resp = HTTP::Client.post("#{@base_url}/open-apis/im/v1/messages?receive_id_type=#{receive_id_type(peer)}",
                headers: HTTP::Headers{
                  "Authorization" => "Bearer #{token.value}",
                  "Content-Type"  => "application/json",
                },
                body: {
                  receive_id: peer,
                  msg_type:   "text",
                  content:    {text: content}.to_json,
                }.to_json)
              body = JSON.parse(resp.body)
              code = body["code"]?.try(&.as_i?) || 0
              if resp.success? && code.zero?
                message_id = body["data"]?.try(&.["message_id"]?).try(&.as_s?)
                Common::ACCOUNT_EVENTS.record("lark", account_id, "send", true, nil)
                return SendResult.success(message_id)
              end
              if resp.status_code == 429 || code == 230020
                provider.invalidate
                raise LarkRateLimited.new("lark rate limited code=#{code}")
              end
              raise LarkOutboundError.new(code, "lark im/v1/messages code=#{code} msg=#{body["msg"]?}")
            rescue ex : LarkRateLimited
              Log.warn { "lark outbound rate limited (account=#{account_id}): #{ex.message}" }
              if attempt >= @max_attempts
                Common::ACCOUNT_EVENTS.record("lark", account_id, "send", false, "lark rate limited")
                return SendResult.error("lark rate limited (account=#{account_id}, attempts=#{attempt})")
              end
              @sleep_fn.call(backoff)
              backoff = {backoff * 2, 30.seconds}.min
            rescue ex : LarkOutboundError
              Log.error { "lark outbound failed (account=#{account_id}, code=#{ex.code})" }
              Common::ACCOUNT_EVENTS.record("lark", account_id, "send", false, "lark code=#{ex.code}")
              return SendResult.error("lark code=#{ex.code} (account=#{account_id})")
            rescue ex : ::Exception
              Log.error(exception: ex) { "lark outbound error (account=#{account_id})" }
              Common::ACCOUNT_EVENTS.record("lark", account_id, "send", false, "lark outbound failed")
              return SendResult.error("lark outbound failed (account=#{account_id})")
            end
          end
        end

        def self.base_url_for(platform : String) : String
          WsEndpoint.domain_for(platform)
        end
      end

      # 出站错误码（不含 token）。
      class LarkOutboundError < ::Exception
        getter code : Int32

        def initialize(@code : Int32, message : String)
          super(message)
        end
      end
    end
  end
end
