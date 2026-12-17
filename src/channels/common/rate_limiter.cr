require "json"
require "../../log"

# 限流桶（M1-WP6，design.md §5.3.1）：按 (账号, 目标) 维度 token bucket。
# 发送前置检查，超限排队/退避；上游限流错误码（企微 45009、飞书 429/230020）→ 冷却。
# M8.8-WP2 #847：`snapshot` 只读桶快照（不补桶、不扣令牌），供 accounts.status。
module Sebas
  module Channels
    module Common
      # 单桶只读快照：target 是桶键的目标段；cooling_until 为冷却截止（墙钟
      # UTC），不在冷却期为 nil。tokens 是纯计算值——快照不回写桶。
      record BucketSnapshot, target : String, tokens : Float64, cooling_until : Time?

      # 限流器只读快照：rate/burst 是配置值；buckets 为已建桶（未建返回空数组）。
      record LimitSnapshot, rate : Float64, burst : Int32, buckets : Array(BucketSnapshot) do
        def to_payload : Hash(String, JSON::Any)
          {
            "rate"    => JSON::Any.new(rate),
            "burst"   => JSON::Any.new(burst.to_i64),
            "buckets" => JSON::Any.new(buckets.map do |bucket|
              cooling = bucket.cooling_until
              JSON::Any.new({
                "target"        => JSON::Any.new(bucket.target),
                "tokens"        => JSON::Any.new(bucket.tokens),
                "cooling_until" => JSON::Any.new(cooling.try(&.to_rfc3339)),
              } of String => JSON::Any)
            end),
          } of String => JSON::Any
        end
      end

      class RateLimiter
        Log = Sebas::Log.for("channels.ratelimit")

        private record Bucket, tokens : Float64, last_refill : Time::Instant, cooling_until : Time::Instant

        getter rate : Float64
        getter burst : Int32

        @buckets = {} of Tuple(String, String) => Bucket
        @mutex = Mutex.new

        def initialize(@rate : Float64, @burst : Int32)
          raise ArgumentError.new("rate must be positive") unless @rate.positive?
          raise ArgumentError.new("burst must be positive") unless @burst.positive?
        end

        # 便捷预设（渠道笔记 §5.3.1）
        def self.wecom_member : RateLimiter
          new(30 / 60.0, 30) # 同成员 30 次/分钟
        end

        def self.lark_peer : RateLimiter
          new(5.0, 5) # 同群/同用户 5 次/秒
        end

        # 只读桶快照（§4.1）：按账号过滤（nil = 全部桶）；tokens 按 elapsed
        # 纯计算、不回写 @buckets，查询不消耗令牌也不改变后续 acquire 的等待。
        def snapshot(account_id : String? = nil) : LimitSnapshot
          now = Time.instant
          @mutex.synchronize do
            buckets = @buckets.compact_map do |key, bucket|
              next if account_id && key[0] != account_id
              tokens = Math.min(@burst.to_f, bucket.tokens + (now - bucket.last_refill).total_seconds * @rate)
              cooling = bucket.cooling_until - now
              cooling_until = cooling > Time::Span.zero ? Time.utc + cooling : nil
              BucketSnapshot.new(key[1], tokens, cooling_until)
            end
            LimitSnapshot.new(@rate, @burst, buckets)
          end
        end

        # 取一个令牌：有则立即返回 true；无则退避排队直到 deadline（§14 M1 验收第 4 条）
        def acquire(account_id : String, target : String, timeout : Time::Span = 5.seconds) : Bool
          deadline = Time.instant + timeout
          loop do
            wait = compute_wait(account_id, target)
            if wait.total_milliseconds <= 0
              return true
            end
            return false if Time.instant + wait > deadline
            sleep wait
          end
        end

        # 上游限流响应（企微 45009 / 飞书 429、230020）→ 冷却排队
        def cool_down(account_id : String, target : String, seconds : Time::Span = 65.seconds) : Nil
          @mutex.synchronize do
            bucket = refill(account_id, target)
            @buckets[{account_id, target}] = Bucket.new(bucket.tokens, bucket.last_refill, Time.instant + seconds)
          end
          Log.warn { "rate limiter cooling down (account=#{account_id} target=#{target} for #{seconds})" }
        end

        # 返回零等待 = 可直接取用（并扣减一个令牌）；否则返回建议等待时长。
        # 单写者池内调用（worker 串行 per session），并发正确性由内部 Mutex 保证。
        private def compute_wait(account_id : String, target : String) : Time::Span
          @mutex.synchronize do
            bucket = refill(account_id, target)
            cooling = bucket.cooling_until - Time.instant
            if cooling > Time::Span.zero
              return cooling
            end
            if bucket.tokens >= 1.0
              @buckets[{account_id, target}] = Bucket.new(bucket.tokens - 1.0, bucket.last_refill, bucket.cooling_until)
              return Time::Span.zero
            end
            Time::Span.new(nanoseconds: ((1.0 - bucket.tokens) / @rate * 1e9).to_i64)
          end
        end

        private def refill(account_id : String, target : String) : Bucket
          key = {account_id, target}
          now = Time.instant
          bucket = @buckets[key]? || Bucket.new(@burst.to_f, now, Time.instant - 1.day)
          elapsed = now - bucket.last_refill
          tokens = Math.min(@burst.to_f, bucket.tokens + elapsed.total_seconds * @rate)
          bucket = Bucket.new(tokens, now, bucket.cooling_until)
          @buckets[key] = bucket
          bucket
        end
      end
    end
  end
end
