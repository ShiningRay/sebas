require "json"
require "../../channels/common/rate_limiter"

# webhook per-hook 限流、内存计数与暴露告警判定（M12.2-WP3 #1028，契约 §4.5/§4.6/§4.7）。
#
# 每个已装载 webhook 一行：mode/rate_limit/counters；仅 security 段存在
# （security_declared）时创建独立 token bucket（复用 Channels::Common::RateLimiter
# 口径，capacity=burst、每秒回填 rps，非阻塞判定）。无 security 的 hook 不建桶，
# 行为零变化；counter 为进程内累计，workflow 重载重建桶但保留仍在注册的计数，
# 消失的 hook 行不再列出；未知 hook 不建行。查询 snapshot 只读、无副作用。
module Sebas
  module Admin
    module HTTP
      record HookRateLimit, rps : Float64, burst : Int32 do
        def to_json(j : JSON::Builder) : Nil
          j.object do
            j.field "rps", rps
            j.field "burst", burst
          end
        end
      end

      record HookDescriptor, hook : String, mode : String, rate_limit : HookRateLimit?

      class HookMetrics
        COUNTER_KEYS = %w[
          requests accepted duplicate auth_rejected missing_idempotency_key
          rate_limited payload_too_large capacity_exceeded
        ]

        private class Entry
          getter hook : String
          property mode : String
          property rate_limit : HookRateLimit?
          property limiter : ::Sebas::Channels::Common::RateLimiter?
          getter counters : Hash(String, Int64)

          def initialize(@hook : String, @mode : String, @rate_limit : HookRateLimit?,
                         @limiter : ::Sebas::Channels::Common::RateLimiter?,
                         @counters : Hash(String, Int64))
          end
        end

        @mutex = Mutex.new
        @entries = {} of String => Entry

        # 按当前已注册 workflow 的 webhook 列表重建状态（启动/每次 workflow 重载）：
        # 仍存在的 hook 保留 counters，桶按新 rate_limit 重建（旧桶清空）；
        # 消失的 hook 行移除，新 hook 从零计数开始。
        def configure(descriptors : Array(HookDescriptor)) : Nil
          @mutex.synchronize do
            next_entries = {} of String => Entry
            descriptors.each do |descriptor|
              existing = @entries[descriptor.hook]?
              counters = existing ? existing.counters : initial_counters
              limiter = descriptor.rate_limit.try do |limit|
                ::Sebas::Channels::Common::RateLimiter.new(limit.rps, limit.burst)
              end
              next_entries[descriptor.hook] = Entry.new(
                descriptor.hook, descriptor.mode, descriptor.rate_limit, limiter, counters)
            end
            @entries = next_entries
          end
          nil
        end

        def known?(hook : String) : Bool
          @mutex.synchronize { @entries.has_key?(hook) }
        end

        def record_request(hook : String) : Nil
          @mutex.synchronize do
            entry = @entries[hook]?
            entry.counters["requests"] += 1 if entry
          end
          nil
        end

        def increment(hook : String, counter : String) : Nil
          @mutex.synchronize do
            entry = @entries[hook]?
            if entry && entry.counters.has_key?(counter)
              entry.counters[counter] += 1
            end
          end
          nil
        end

        # 非阻塞令牌判定：该 hook 未启用限流/未知时放行；否则取一个令牌，
        # 无令牌立即 false（不等待、不排队）。
        def allow?(hook : String) : Bool
          limiter = @mutex.synchronize { @entries[hook]?.try(&.limiter) }
          return true unless limiter
          limiter.acquire("hook", hook, timeout: Time::Span.zero)
        end

        # 只读快照（按 hook 名排序）；不触发 refill/扣令牌/回写计数器。
        def snapshot : Hash(String, JSON::Any)
          hooks = @mutex.synchronize do
            @entries.keys.sort!.map { |hook| entry_payload(@entries[hook]) }
          end
          {"hooks" => JSON::Any.new(hooks)}
        end

        # 契约 §4.6：bind 非回环 = 127.0.0.0/8、::1、localhost 之外的任意值。
        def self.loopback_bind?(bind : String) : Bool
          value = bind.strip
          value = value[1...-1] if value.starts_with?("[") && value.ends_with?("]")
          lower = value.downcase
          return true if lower == "localhost" || lower == "::1" || lower == "0:0:0:0:0:0:0:1"
          parts = lower.split('.')
          return false unless parts.size == 4
          return false unless parts.all? { |part| part.matches?(/\A[0-9]{1,3}\z/) && part.to_i <= 255 }
          parts[0] == "127"
        end

        private def entry_payload(entry : Entry) : JSON::Any
          rate_limit = if limit = entry.rate_limit
                         JSON::Any.new({
                           "rps"   => JSON::Any.new(limit.rps),
                           "burst" => JSON::Any.new(limit.burst.to_i64),
                         } of String => JSON::Any)
                       else
                         JSON::Any.new(nil)
                       end
          counters = {} of String => JSON::Any
          COUNTER_KEYS.each do |key|
            counters[key] = JSON::Any.new(entry.counters[key]? || 0_i64)
          end
          JSON::Any.new({
            "hook"       => JSON::Any.new(entry.hook),
            "mode"       => JSON::Any.new(entry.mode),
            "rate_limit" => rate_limit,
            "counters"   => JSON::Any.new(counters),
          } of String => JSON::Any)
        end

        private def initial_counters : Hash(String, Int64)
          counters = {} of String => Int64
          COUNTER_KEYS.each { |key| counters[key] = 0_i64 }
          counters
        end
      end
    end
  end
end
