# frozen_string_literal: true

require "json"
require "digest/sha256"
require "../../log"
require "../../agents/context/contract"
require "../../agents/context/token_budget"
require "../../agents/context/settings"
require "../../platform/store/context_audit_store"
require "../../platform/store/topic_segment_store"
require "./compactor"
require "./llm_compactor"

# SessionCompactor 运行时与 builtin 适配（M12.7-WP4 #1157，契约 §8 / E10–E12）：
# - 新契约 Context::SessionCompactor 输入不可变 MessageRange+预算，输出摘要/保留边界/
#   来源消息 ids/审计元数据；旧 Sessions::Compaction::SessionCompactor 经
#   BuiltinCompactor 适配（输入仍为 transcript content 列表，旧 llm_compactor/idle_sealer
#   提示词与调用口径逐字节保持）；
# - 宿主校验输出并重算预算/大小/来源 hash/插件版本快照；失败默认 fail-closed 并写
#   结构化审计（日志 + session_compaction_audits）；显式 on_error: builtin 仅一次有界
#   回退且审计/状态可见；
# - 压缩提交/原子 checkpoint/历史保留仍归宿主（Store#seal_topic_segment 事务）；
# - 插件派发留 seam（resolver 返回 CompactorSnapshot），WP5 接入 §12 runner。
module Sebas
  module Context
    MAX_COMPACTION_SUMMARY_CHARS = 8_000

    class CompactionTimeoutError < ::Exception
    end

    record CompactorSnapshot,
      compactor : SessionCompactor?,
      id : String,
      version : String? = nil,
      plugin_id : String? = nil,
      error_code : String? = nil,
      error_message : String? = nil do
      def ok? : Bool
        !@compactor.nil? && @error_code.nil?
      end

      def builtin? : Bool
        @plugin_id.nil? && @id == BUILTIN
      end

      def self.builtin(compactor : SessionCompactor, version : String = "builtin") : CompactorSnapshot
        new(compactor, BUILTIN, version)
      end

      def self.plugin(plugin_id : String, compactor : SessionCompactor,
                      version : String? = nil) : CompactorSnapshot
        new(compactor, "#{PLUGIN_PREFIX}#{plugin_id}", version, plugin_id)
      end

      def self.unavailable(plugin_id : String,
                           message : String = "plugin session compactor dispatch unavailable") : CompactorSnapshot
        new(nil, "#{PLUGIN_PREFIX}#{plugin_id}", nil, plugin_id, ERROR_CONTRACT_UNAVAILABLE, message)
      end
    end

    record CompactionTask,
      session_key : String,
      agent_id : String? = nil,
      segment_id : String? = nil,
      anchor : Int64? = nil,
      source : String = "unknown",
      event_id : String? = nil

    module CompactionSupport
      extend self

      def source_hash(input : SessionCompactorInput) : String
        canonical = JSON.build do |json|
          json.array do
            input.messages.each do |message|
              json.object do
                json.field "id", message.id
                json.field "role", message.role
                json.field "content_sha256", Digest::SHA256.hexdigest(message.content)
              end
            end
          end
        end
        Digest::SHA256.hexdigest(canonical)
      end

      def summary_hash(summary : String) : String
        Digest::SHA256.hexdigest(summary)
      end

      def agent_of(session_key : String) : String
        name = session_key.split(":")[1]?
        name && !name.empty? ? name : "main"
      end
    end

    # 旧压缩实现到新契约的内置适配器；保留旧实现的输入/摘要/计数口径。
    class BuiltinCompactor < SessionCompactor
      getter legacy : ::Sebas::Sessions::Compaction::SessionCompactor
      getter summary_version : String

      def initialize(@legacy : ::Sebas::Sessions::Compaction::SessionCompactor,
                     summary_version : String? = nil)
        @summary_version = summary_version || BuiltinCompactor.default_summary_version(@legacy)
      end

      def self.default_summary_version(legacy : ::Sebas::Sessions::Compaction::SessionCompactor) : String
        if legacy.is_a?(::Sebas::Sessions::Compaction::LLMCompactor)
          "llm_prompt_v#{::Sebas::Sessions::Compaction::LLMCompactor::PROMPT_VERSION}"
        else
          "builtin.v1"
        end
      end

      def compact(input : SessionCompactorInput) : SessionCompactorOutput
        session_key = input.scope.try(&.session_key) || ""
        transcript = input.messages.map(&.content)
        result = @legacy.compact(session_key, transcript)
        total = input.messages.size
        dropped = result.dropped_count < 0 ? 0 : result.dropped_count
        dropped = total if dropped > total
        retained = total - dropped
        first_retained = retained > 0 ? input.messages[dropped]?.try(&.id) : nil
        estimated = result.summary_tokens >= 0 ? result.summary_tokens : TokenEstimate.estimate(result.summary).to_i32
        audit = CompactionAudit.new(@summary_version, nil, nil, estimated, nil)
        SessionCompactorOutput.new(result.summary,
          RetentionBoundary.new(first_retained, retained, dropped),
          input.source_message_ids, audit)
      end
    end

    class CompactionOutcome
      getter output : SessionCompactorOutput?
      getter error_code : String?
      getter error_message : String?
      getter? fallback_used : Bool
      getter primary_error_code : String?
      getter compactor_id : String
      getter compactor_version : String?
      getter plugin_id : String?
      getter plugin_version : String?
      getter summary_hash : String?
      getter source_hash : String?
      getter previous_summary_hash : String?
      getter source_first_message_id : String?
      getter source_last_message_id : String?
      getter audit : Hash(String, JSON::Any)
      getter audit_record : ::Sebas::Platform::Store::CompactionAuditRecord?

      def initialize(@output : SessionCompactorOutput?, @error_code : String?,
                     @error_message : String?, @fallback_used : Bool,
                     @primary_error_code : String?, @compactor_id : String,
                     @compactor_version : String?, @plugin_id : String?,
                     @plugin_version : String?, @summary_hash : String?,
                     @source_hash : String?, @previous_summary_hash : String?,
                     @source_first_message_id : String?, @source_last_message_id : String?,
                     @audit : Hash(String, JSON::Any),
                     @audit_record : ::Sebas::Platform::Store::CompactionAuditRecord?)
      end

      def ok? : Bool
        !@output.nil? && @error_code.nil?
      end

      def failure? : Bool
        !ok?
      end

      def summary : String
        @output.try(&.summary) || ""
      end

      def summary_tokens : Int32?
        @output.try(&.audit.estimated_tokens)
      end

      def summary_version : String?
        @output.try(&.audit.summary_version)
      end

      def status : String
        return "failed" unless ok?
        @fallback_used ? "fallback" : "success"
      end

      def audit_json : String
        @audit.to_json
      end

      def topic_segment_summary : ::Sebas::Platform::Store::TopicSegmentSummary
        output = @output || raise ::Exception.new("compaction failed: #{@error_code}")
        boundary = output.retention_boundary
        ::Sebas::Platform::Store::TopicSegmentSummary.new(
          output.summary, output.audit.estimated_tokens, nil, false, nil,
          output.audit.summary_version, @summary_hash, @source_hash,
          @source_first_message_id, @source_last_message_id, output.source_message_ids,
          boundary.first_retained_message_id, boundary.retained_messages,
          boundary.dropped_messages, @previous_summary_hash,
          @audit_record.try(&.audit_json))
      end
    end
  end
end
