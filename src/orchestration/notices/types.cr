require "digest/sha256"
require "json"
require "random/secure"
require "./errors"
require "./admission"

# Agent 广播核心值对象与校验（M12.6-WP1 #1065，契约 agent-broadcast-notices.md
# §5.1/§5.2）。纯核心：不依赖 Gateway / 调度器 / 渠道适配器，admission 经
# 外部回调注入；落库由平台 Store 的 NoticeStoreMethods 承担。
module Sebas
  module Orchestration
    module Notices
      module Validation
        extend self

        def valid_utf8?(value : String) : Bool
          value.valid_encoding?
        end

        def valid_kind?(value : String) : Bool
          valid_utf8?(value) && value.bytesize <= KIND_MAX_BYTES && KIND_PATTERN.matches?(value)
        end

        def valid_source?(value : String) : Bool
          valid_utf8?(value) && value.bytesize <= SOURCE_MAX_BYTES && SOURCE_PATTERN.matches?(value)
        end

        def valid_broadcast_id?(value : String) : Bool
          valid_utf8?(value) && value.bytesize <= BROADCAST_ID_MAX_BYTES &&
            BROADCAST_ID_PATTERN.matches?(value)
        end

        def valid_agent_id?(value : String) : Bool
          valid_utf8?(value) && value.bytesize <= AGENT_ID_MAX_BYTES &&
            AGENT_ID_PATTERN.matches?(value)
        end

        def valid_created_at?(value : String) : Bool
          valid_utf8?(value) && !value.empty? && value.bytesize <= CREATED_AT_MAX_BYTES &&
            !value.each_char.any? { |character| character.ord < 0x20 || character.ord == 0x7f }
        end

        def validate_limits!(limits : Limits) : Nil
          limits.validate!
        end

        def validate_kind!(kind : String) : Nil
          unless valid_kind?(kind)
            raise ValidationError.new("kind 非法（短标识，1..#{KIND_MAX_BYTES} 字节）：#{kind.inspect}",
              "invalid_kind")
          end
        end

        def validate_severity!(severity : String) : Nil
          unless SEVERITIES.includes?(severity)
            raise ValidationError.new("severity 必须是 #{SEVERITIES.join("|")}：#{severity.inspect}",
              "invalid_severity")
          end
        end

        def validate_source!(source : String) : Nil
          unless valid_source?(source)
            raise ValidationError.new("source 非法（短标识，1..#{SOURCE_MAX_BYTES} 字节）：#{source.inspect}",
              "invalid_source")
          end
        end

        def validate_broadcast_id!(broadcast_id : String) : Nil
          unless valid_broadcast_id?(broadcast_id)
            raise ValidationError.new(
              "broadcast_id 非法：#{broadcast_id.inspect}", "invalid_broadcast_id"
            )
          end
        end

        def validate_created_at!(created_at : String) : Nil
          unless valid_created_at?(created_at)
            raise ValidationError.new(
              "created_at 非法：#{created_at.inspect}", "invalid_created_at"
            )
          end
        end

        def validate_title!(title : String?) : Nil
          return if title.nil?
          unless valid_utf8?(title)
            raise ValidationError.new("title 非法 UTF-8", "invalid_title")
          end
          if title.bytesize > TITLE_MAX_BYTES
            raise ValidationError.new(
              "title 超过 #{TITLE_MAX_BYTES} 字节（got #{title.bytesize}）", "title_too_long"
            )
          end
        end

        def validate_body!(body : String, limits : Limits) : Nil
          unless valid_utf8?(body)
            raise ValidationError.new("body 非法 UTF-8", "invalid_body")
          end
          if body.empty? || body.strip.empty?
            raise ValidationError.new("body 不能为空", "invalid_body")
          end
          if body.bytesize > limits.max_body_bytes
            raise ValidationError.new(
              "body 超过 notices.max_body_bytes=#{limits.max_body_bytes}（got #{body.bytesize}）",
              "body_too_large"
            )
          end
        end

        # 目标快照：逐项校验、排序、去重；超上限拒绝且不返回部分结果。
        def normalize_targets!(values : Array(String), limits : Limits) : Array(String)
          seen = Set(String).new
          values.each do |value|
            unless valid_agent_id?(value)
              raise ValidationError.new("目标 agent 非法：#{value.inspect}", "invalid_target")
            end
            seen << value
          end
          targets = seen.to_a.sort
          if targets.size > limits.max_targets
            raise ValidationError.new(
              "目标数 #{targets.size} 超过 notices.max_targets=#{limits.max_targets}",
              "too_many_targets"
            )
          end
          targets
        end

        def normalize_broadcast!(broadcast : Broadcast, limits : Limits) : Broadcast
          validate_limits!(limits)
          validate_broadcast_id!(broadcast.broadcast_id)
          validate_kind!(broadcast.kind)
          validate_severity!(broadcast.severity)
          validate_title!(broadcast.title)
          validate_body!(broadcast.body, limits)
          validate_source!(broadcast.source)
          validate_created_at!(broadcast.created_at)
          targets = normalize_targets!(broadcast.targets_snapshot, limits)
          Broadcast.new(
            broadcast.broadcast_id, broadcast.kind, broadcast.severity, broadcast.title,
            broadcast.body, broadcast.source, broadcast.created_at, targets
          )
        end

        # 指纹只覆盖内容字段（kind/severity/title/body/source）；created_at 与
        # 目标快照不参与，保证同 id 重发按内容判等且不改已存快照。
        def fingerprint(kind : String, severity : String, title : String?, body : String,
                        source : String) : String
          payload = JSON.build do |json|
            json.array do
              json.string(kind)
              json.string(severity)
              if value = title
                json.string(value)
              else
                json.null
              end
              json.string(body)
              json.string(source)
            end
          end
          Digest::SHA256.hexdigest(payload)
        end

        def delivery_id(broadcast_id : String, agent_id : String) : String
          "notice:#{broadcast_id}:#{agent_id}"
        end

        def session_key(agent_id : String) : String
          "agent:#{agent_id}:internal:notice:system"
        end

        def validate_delivery_status!(status : String, reason : String?) : Nil
          unless DELIVERY_STATUSES.includes?(status)
            raise ValidationError.new("delivery status 非法：#{status.inspect}",
              "invalid_delivery_status")
          end
          case status
          when "accepted"
            unless reason.nil?
              raise ValidationError.new("accepted delivery 不得带 reason", "invalid_delivery_reason")
            end
          when "rejected"
            unless reason == ADMISSION_REJECTED_REASON
              raise ValidationError.new(
                "rejected delivery reason 必须为 #{ADMISSION_REJECTED_REASON}",
                "invalid_delivery_reason"
              )
            end
          when "skipped"
            unless reason == "unknown_agent" || reason == "session_archived"
              raise ValidationError.new(
                "skipped delivery reason 必须为 unknown_agent|session_archived",
                "invalid_delivery_reason"
              )
            end
          end
        end
      end

      # 广播事实：一条广播 = broadcasts 表一行；targets_snapshot 为排序去重后的
      # agent id 数组（存储层以 JSON 数组文本落库）。
      record Broadcast,
        broadcast_id : String,
        kind : String,
        severity : String,
        title : String?,
        body : String,
        source : String,
        created_at : String,
        targets_snapshot : Array(String) do
        def fingerprint : String
          Validation.fingerprint(kind, severity, title, body, source)
        end

        def targets_snapshot_json : String
          targets_snapshot.to_json
        end

        def delivery_id_for(agent_id : String) : String
          Validation.delivery_id(broadcast_id, agent_id)
        end

        def session_key_for(agent_id : String) : String
          Validation.session_key(agent_id)
        end

        def validate!(limits : Limits = Limits.default) : Broadcast
          Validation.normalize_broadcast!(self, limits)
        end

        def to_json : String
          JSON.build do |json|
            json.object do
              json.field "broadcast_id", broadcast_id
              json.field "kind", kind
              json.field "severity", severity
              json.field "title", title
              json.field "body", body
              json.field "source", source
              json.field "created_at", created_at
              json.field "targets_snapshot" do
                json.array { targets_snapshot.each { |agent| json.string(agent) } }
              end
            end
          end
        end

        def to_h : Hash(String, JSON::Any)
          JSON.parse(to_json).as_h
        end
      end

      # 单目标投递（broadcast_deliveries 表一行；主键 (broadcast_id, agent_id)，
      # delivery_id 全局唯一且确定性派生）。
      record BroadcastDelivery,
        broadcast_id : String,
        agent_id : String,
        delivery_id : String,
        session_key : String,
        status : String,
        reason : String?,
        batch_id : String?,
        updated_at : String do
        def accepted? : Bool
          status == "accepted"
        end

        def rejected? : Bool
          status == "rejected"
        end

        def skipped? : Bool
          status == "skipped"
        end

        def validate! : Nil
          Validation.validate_delivery_status!(status, reason)
        end

        def to_json : String
          JSON.build do |json|
            json.object do
              json.field "broadcast_id", broadcast_id
              json.field "agent_id", agent_id
              json.field "delivery_id", delivery_id
              json.field "session_key", session_key
              json.field "status", status
              json.field "reason", reason
              json.field "batch_id", batch_id
              json.field "updated_at", updated_at
            end
          end
        end

        def to_h : Hash(String, JSON::Any)
          JSON.parse(to_json).as_h
        end
      end

      # 回执中的 {agent, reason} 条目。
      record AgentReason, agent : String, reason : String do
        def to_json : String
          JSON.build do |json|
            json.object do
              json.field "agent", agent
              json.field "reason", reason
            end
          end
        end

        def to_h : Hash(String, JSON::Any)
          JSON.parse(to_json).as_h
        end
      end

      # 聚合回执：只反映 admission 结果（accepted 不等于 LLM 已完成）；
      # total = accepted + duplicate + rejected.size + skipped.size，数组按 agent 排序。
      record BroadcastReceipt,
        broadcast_id : String,
        total : Int32,
        accepted : Int32,
        duplicate : Int32,
        rejected : Array(AgentReason),
        skipped : Array(AgentReason) do
        def to_json : String
          JSON.build do |json|
            json.object do
              json.field "broadcast_id", broadcast_id
              json.field "total", total
              json.field "accepted", accepted
              json.field "duplicate", duplicate
              json.field "rejected" do
                json.array do
                  rejected.each do |item|
                    json.object do
                      json.field "agent", item.agent
                      json.field "reason", item.reason
                    end
                  end
                end
              end
              json.field "skipped" do
                json.array do
                  skipped.each do |item|
                    json.object do
                      json.field "agent", item.agent
                      json.field "reason", item.reason
                    end
                  end
                end
              end
            end
          end
        end

        def to_h : Hash(String, JSON::Any)
          JSON.parse(to_json).as_h
        end

        def consistent? : Bool
          total == accepted + duplicate + rejected.size + skipped.size
        end
      end
    end
  end
end
