require "json"
require "../../orchestration/notices/notices"
require "../../platform/config/reload"
require "../../platform/store/store"
require "./result"

# 管理面 notices.broadcast / notices.list 的唯一语义实现（M12.6-WP3 #1067；
# 契约 agent-broadcast-notices.md §5.4）。IPC 与 HTTP 同源经 Commands；
# 两者都需 token（handler 默认匿名=false），未注入服务时 Commands 层回 501。
#
# - broadcast：参数闭集校验 → 当前 Config 快照的目标/上限 → Notices::Broadcaster
#   持久化与逐目标 admission（Gateway 注入 admit_notice 回调）；校验失败 400
#   不落广播；同 broadcast_id 同内容幂等、不同内容 409 broadcast_id_conflict。
# - list：只读；limit 1..200 缺省 50，按 created_at 倒序；无 broadcast_id 摘要、
#   带 broadcast_id 正文与逐目标 deliveries，未知 404；不返回凭据/密钥。
# - 日志只记 broadcast_id/kind/状态计数，不记正文/标题。
module Sebas
  module Admin
    module Service
      class NoticesService
        Log = Sebas::Log.for("admin.notices")

        DEFAULT_LIMIT =  50
        MAX_LIMIT     = 200
        FIXED_SOURCE  = "operator"

        BROADCAST_PARAMS = %w[body severity title kind broadcast_id]
        LIST_PARAMS      = %w[limit broadcast_id]
        PROTOCOL_PARAMS  = %w[type id]

        private record BroadcastInput,
          body : String,
          severity : String,
          title : String?,
          kind : String,
          broadcast_id : String?

        private record ListInput, limit : Int32, broadcast_id : String?

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @targets : Proc(Array(String))? = nil,
                       @config_provider : Proc(::Sebas::Platform::Config::NoticesConfig)? = nil,
                       @admit : Proc(::Sebas::Orchestration::Notices::Delivery,
                                     ::Sebas::Orchestration::Notices::AdmissionOutcome)? = nil)
        end

        def broadcast(params : Hash(String, JSON::Any)) : Result
          unknown = reject_unknown(params, BROADCAST_PARAMS)
          return unknown if unknown
          parsed = parse_broadcast(params)
          return parsed if parsed.is_a?(Result)
          input = parsed
          cfg = current_config
          limits = ::Sebas::Orchestration::Notices::Limits.new(
            max_targets: cfg.max_targets, max_body_bytes: cfg.max_body_bytes
          )
          now = Time.utc
          request = ::Sebas::Orchestration::Notices::Broadcast.new(
            input.broadcast_id || ::Sebas::Orchestration::Notices.generate_broadcast_id,
            input.kind, input.severity, input.title, input.body, FIXED_SOURCE,
            now.to_rfc3339, current_targets
          )
          begin
            receipt = emit_broadcast(request, limits, now)
            Log.info do
              "notices.broadcast broadcast_id=#{receipt.broadcast_id} kind=#{input.kind} " \
              "total=#{receipt.total} accepted=#{receipt.accepted} " \
              "duplicate=#{receipt.duplicate} rejected=#{receipt.rejected.size} " \
              "skipped=#{receipt.skipped.size}"
            end
            Result.ok(receipt.to_h)
          rescue ex : ::Sebas::Orchestration::Notices::BroadcastConflictError
            Result.failure(ex.message.to_s, 409, ex.code)
          rescue ex : ::Sebas::Orchestration::Notices::ValidationError
            Result.invalid(ex.message.to_s, ex.code)
          rescue ex : ::Sebas::Orchestration::Notices::Error
            Result.failure(ex.message.to_s, 500, ex.code)
          rescue ex : ::Exception
            Log.error(exception: ex) { "notices.broadcast failed" }
            Result.failure("notices.broadcast failed", 500)
          end
        end

        def list(params : Hash(String, JSON::Any)) : Result
          unknown = reject_unknown(params, LIST_PARAMS)
          return unknown if unknown
          parsed = parse_list(params)
          return parsed if parsed.is_a?(Result)
          input = parsed
          if id = input.broadcast_id
            broadcast = @store.broadcast?(id)
            return Result.failure("not_found: broadcast #{id}", 404, "not_found") unless broadcast
            deliveries = @store.deliveries(id)
            counts = @store.delivery_status_counts(id)
            Result.ok(detail_payload(broadcast, deliveries, counts))
          else
            rows = @store.broadcasts(input.limit)
            Result.ok(summary_payload(rows))
          end
        end

        private def emit_broadcast(request : ::Sebas::Orchestration::Notices::Broadcast,
                                   limits : ::Sebas::Orchestration::Notices::Limits,
                                   now : Time) : ::Sebas::Orchestration::Notices::BroadcastReceipt
          broadcaster = ::Sebas::Orchestration::Notices::Broadcaster.new(@store, limits)
          callback = @admit
          unless callback
            return broadcaster.emit(request, limits, now)
          end
          cache = {} of String => ::Sebas::Orchestration::Notices::Broadcast
          broadcaster.emit(request, limits, now) do |row|
            stored = cache[row.broadcast_id] ||= @store.broadcast(row.broadcast_id)
            callback.call(::Sebas::Orchestration::Notices::Delivery.build(row, stored))
          end
        end

        private def current_config : ::Sebas::Platform::Config::NoticesConfig
          provider = @config_provider
          provider ? provider.call : ::Sebas::Platform::Config::CURRENT.get.notices
        end

        private def current_targets : Array(String)
          provider = @targets
          provider ? provider.call : ::Sebas::Platform::Config::CURRENT.get.agents.keys
        end

        private def reject_unknown(params : Hash(String, JSON::Any),
                                   allowed : Array(String)) : Result?
          unknown = params.keys.reject do |key|
            allowed.includes?(key) || PROTOCOL_PARAMS.includes?(key)
          end
          return if unknown.empty?
          Result.invalid("unknown field(s): #{unknown.sort.join(", ")}")
        end

        private def parse_broadcast(params : Hash(String, JSON::Any)) : BroadcastInput | Result
          body = required_string(params, "body")
          return body if body.is_a?(Result)
          severity = optional_string(params, "severity")
          return severity if severity.is_a?(Result)
          title = optional_string(params, "title")
          return title if title.is_a?(Result)
          kind = optional_string(params, "kind")
          return kind if kind.is_a?(Result)
          broadcast_id = optional_string(params, "broadcast_id")
          return broadcast_id if broadcast_id.is_a?(Result)
          BroadcastInput.new(
            body.as(String),
            severity.as(String?) || "info",
            title.as(String?),
            kind.as(String?) || "operator",
            broadcast_id.as(String?)
          )
        end

        private def parse_list(params : Hash(String, JSON::Any)) : ListInput | Result
          limit = parse_limit(params)
          return limit if limit.is_a?(Result)
          broadcast_id = optional_string(params, "broadcast_id")
          return broadcast_id if broadcast_id.is_a?(Result)
          if (id = broadcast_id) && id.strip.empty?
            return Result.invalid("broadcast_id must be a non-empty string")
          end
          ListInput.new(limit.as(Int32), broadcast_id.as(String?))
        end

        private def required_string(params : Hash(String, JSON::Any), key : String) : String | Result
          raw = params[key]?
          return Result.invalid("#{key} is required") if raw.nil? || raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a string") unless value
          value
        end

        private def optional_string(params : Hash(String, JSON::Any),
                                    key : String) : String? | Result
          raw = params[key]?
          return unless raw
          return if raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("#{key} must be a string") unless value
          value
        end

        private def parse_limit(params : Hash(String, JSON::Any)) : Int32 | Result
          raw = params["limit"]?
          return DEFAULT_LIMIT if raw.nil? || raw.raw.nil?
          value = raw.raw.as?(Int64) || raw.raw.as?(Int32).try(&.to_i64)
          unless value && value >= 1 && value <= MAX_LIMIT
            return Result.invalid("limit must be an integer between 1 and #{MAX_LIMIT}")
          end
          value.to_i32
        end

        private def summary_payload(rows : Array(::Sebas::Orchestration::Notices::Broadcast)) : Hash(String, JSON::Any)
          summaries = rows.map do |row|
            counts = @store.delivery_status_counts(row.broadcast_id)
            JSON::Any.new(summary_json(row, counts))
          end
          {
            "broadcasts" => JSON::Any.new(summaries),
            "notices"    => JSON::Any.new(summaries),
          } of String => JSON::Any
        end

        private def summary_json(row : ::Sebas::Orchestration::Notices::Broadcast,
                                 counts : Hash(String, Int64)) : Hash(String, JSON::Any)
          accepted = counts["accepted"]? || 0_i64
          rejected = counts["rejected"]? || 0_i64
          skipped = counts["skipped"]? || 0_i64
          total = accepted + rejected + skipped
          counts_json = JSON::Any.new({
            "total"    => JSON::Any.new(total),
            "accepted" => JSON::Any.new(accepted),
            "rejected" => JSON::Any.new(rejected),
            "skipped"  => JSON::Any.new(skipped),
          } of String => JSON::Any)
          {
            "broadcast_id" => JSON::Any.new(row.broadcast_id),
            "kind"         => JSON::Any.new(row.kind),
            "severity"     => JSON::Any.new(row.severity),
            "title"        => nullable(row.title),
            "source"       => JSON::Any.new(row.source),
            "created_at"   => JSON::Any.new(row.created_at),
            "total"        => JSON::Any.new(total),
            "accepted"     => JSON::Any.new(accepted),
            "rejected"     => JSON::Any.new(rejected),
            "skipped"      => JSON::Any.new(skipped),
            "counts"       => counts_json,
          } of String => JSON::Any
        end

        private def detail_payload(broadcast : ::Sebas::Orchestration::Notices::Broadcast,
                                   deliveries : Array(::Sebas::Orchestration::Notices::BroadcastDelivery),
                                   counts : Hash(String, Int64)) : Hash(String, JSON::Any)
          broadcast_json = JSON::Any.new(broadcast.to_h)
          delivery_items = deliveries.map { |delivery| JSON::Any.new(delivery_json(delivery)) }
          accepted = counts["accepted"]? || 0_i64
          rejected = counts["rejected"]? || 0_i64
          skipped = counts["skipped"]? || 0_i64
          total = accepted + rejected + skipped
          payload = broadcast.to_h
          payload["broadcast"] = broadcast_json
          payload["deliveries"] = JSON::Any.new(delivery_items)
          payload["total"] = JSON::Any.new(total)
          payload["accepted"] = JSON::Any.new(accepted)
          payload["rejected"] = JSON::Any.new(rejected)
          payload["skipped"] = JSON::Any.new(skipped)
          payload["counts"] = JSON::Any.new({
            "total"    => JSON::Any.new(total),
            "accepted" => JSON::Any.new(accepted),
            "rejected" => JSON::Any.new(rejected),
            "skipped"  => JSON::Any.new(skipped),
          } of String => JSON::Any)
          payload
        end

        private def delivery_json(delivery : ::Sebas::Orchestration::Notices::BroadcastDelivery) : Hash(String, JSON::Any)
          {
            "agent_id"    => JSON::Any.new(delivery.agent_id),
            "delivery_id" => JSON::Any.new(delivery.delivery_id),
            "session_key" => JSON::Any.new(delivery.session_key),
            "status"      => JSON::Any.new(delivery.status),
            "reason"      => nullable(delivery.reason),
            "batch_id"    => nullable(delivery.batch_id),
            "updated_at"  => JSON::Any.new(delivery.updated_at),
          } of String => JSON::Any
        end

        private def nullable(value : String?) : JSON::Any
          value ? JSON::Any.new(value) : JSON::Any.new(nil)
        end
      end
    end
  end
end
