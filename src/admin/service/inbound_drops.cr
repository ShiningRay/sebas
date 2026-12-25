# 管理面 inbound.drops.list 的唯一语义实现（M12.3-WP3 #1040；契约
# email-inbound-normalization.md §5.5）：IPC 与 HTTP 同源经 Commands，只读、
# 需管理 token（非匿名）；只返回 drop 元数据，绝不返回正文/原邮件/凭据。
require "json"
require "../../platform/store/store"
require "./result"

module Sebas
  module Admin
    module Service
      module InboundDrops
        DEFAULT_LIMIT =  50
        MAX_LIMIT     = 200

        def self.list(store : ::Sebas::Platform::Store::Store,
                      params : Hash(String, JSON::Any)) : Result
          limit = parse_limit(params)
          return limit if limit.is_a?(Result)
          session_key = parse_session_key(params)
          return session_key if session_key.is_a?(Result)
          rows = store.inbound_drops(limit, session_key)
          Result.ok({"drops" => JSON::Any.new(rows.map { |row| drop_json(row) })})
        end

        private def self.parse_limit(params : Hash(String, JSON::Any)) : Int32 | Result
          raw = params["limit"]?
          return DEFAULT_LIMIT if raw.nil? || raw.raw.nil?
          value = raw.raw.as?(Int64) || raw.raw.as?(Int32).try(&.to_i64)
          unless value && value >= 1 && value <= MAX_LIMIT
            return Result.invalid("limit must be an integer between 1 and #{MAX_LIMIT}")
          end
          value.to_i32
        end

        private def self.parse_session_key(params : Hash(String, JSON::Any)) : String? | Result
          raw = params["session_key"]?
          return unless raw
          return if raw.raw.nil?
          value = raw.as_s?
          return Result.invalid("session_key must be a string") unless value
          return Result.invalid("session_key must not be blank") if value.strip.empty?
          value
        end

        private def self.drop_json(row : ::Sebas::Platform::Store::InboundDropRow) : JSON::Any
          JSON::Any.new({
            "id"           => JSON::Any.new(row.id),
            "event_id"     => JSON::Any.new(row.event_id),
            "session_key"  => nullable(row.session_key),
            "channel_type" => JSON::Any.new(row.channel_type),
            "account_id"   => JSON::Any.new(row.account_id),
            "peer"         => JSON::Any.new(row.peer),
            "reason"       => JSON::Any.new(row.reason),
            "bytes"        => JSON::Any.new(row.bytes.to_i64),
            "created_at"   => JSON::Any.new(row.created_at),
            "notified_at"  => nullable(row.notified_at),
          } of String => JSON::Any)
        end

        private def self.nullable(value : String?) : JSON::Any
          value ? JSON::Any.new(value) : JSON::Any.new(nil)
        end
      end
    end
  end
end
