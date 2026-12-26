require "json"
require "../agents/context/contract"

# 上下文扩展点插件线协议（M12.7-WP5 #1158）：
# - 插件经 manifest actions 声明并注册 `context.build` / `context.compact`
#   两个显式 action（不占用 observe hook），经 §12 runner 同步调用；
# - 输入/输出是宿主契约类型的受控 JSON 投影，插件输出由本层做严格类型/
#   尺寸校验，再交回 WP3/WP4 宿主校验（不可删段/记忆引用/预算/来源/版本）；
# - 检索只能经宿主 capability `context.retrieval`，本层不读取凭据、文件或
#   网络；日志与错误只含稳定错误码/长度计数，不含正文、查询或凭据。
module Sebas
  module Plugins
    module ContextProtocol
      extend self

      CONTRACT_VERSION        = 1
      BUILDER_ACTION          = "context.build"
      COMPACTOR_ACTION        = "context.compact"
      RETRIEVAL_CAPABILITY    = "context.retrieval"
      MAX_BUILDER_MESSAGES    =    256
      MAX_MESSAGE_BYTES       = 65_536
      MAX_COMPACTOR_MESSAGES  =    512
      MAX_SUMMARY_BYTES       = 32_768
      MAX_TEXT_LIST_ENTRIES   =     64
      MAX_TEXT_ENTRY_BYTES    =    512
      MAX_DIAGNOSTIC_WARNINGS =     16

      BUILDER_INPUT_KEYS = %w[
        contract_version scope current_input history memory model budget
        mandatory_segments react_messages round history_window
      ]
      BUILDER_OUTPUT_KEYS = %w[messages referenced_memory_ids diagnostics]
      MESSAGE_KEYS        = %w[role content message_id source_message_ids mandatory segment]
      DIAGNOSTIC_KEYS     = %w[
        budget_tokens estimated_tokens advisory_tokens truncated truncation
        fallback_used warnings metadata
      ]
      COMPACTOR_OUTPUT_KEYS = %w[
        summary summary_version retention_boundary source_message_ids
        estimated_tokens source_hash audit
      ]
      RETENTION_KEYS = %w[first_retained_message_id retained_messages dropped_messages]
      AUDIT_KEYS     = %w[summary_version estimated_tokens source_hash]

      def builder_payload(input : ::Sebas::Context::ContextBuilderInput) : JSON::Any
        JSON::Any.new({
          "contract_version" => JSON::Any.new(CONTRACT_VERSION.to_i64),
          "scope"            => scope_json(input.scope),
          "current_input"    => JSON::Any.new(input.current_input),
          "history"          => JSON::Any.new(input.history.messages.map do |message|
            transcript_json(message)
          end),
          "memory" => JSON::Any.new(input.memory.entries.map do |entry|
            memory_json(entry)
          end),
          "model"              => model_json(input.model),
          "budget"             => budget_json(input.budget),
          "mandatory_segments" => JSON::Any.new(input.mandatory_segments.map do |segment|
            JSON::Any.new({
              "kind"       => JSON::Any.new(segment.kind),
              "content"    => JSON::Any.new(segment.content),
              "role"       => JSON::Any.new(segment.role),
              "message_id" => nullable_string(segment.message_id),
            } of String => JSON::Any)
          end),
          "react_messages" => JSON::Any.new(input.react_messages.map do |message|
            context_message_json(message)
          end),
          "round"          => JSON::Any.new(input.round.to_i64),
          "history_window" => nullable_int(input.history_window),
        } of String => JSON::Any)
      end

      def compactor_payload(input : ::Sebas::Context::SessionCompactorInput) : JSON::Any
        messages = input.messages
        if messages.size > MAX_COMPACTOR_MESSAGES
          raise ::Sebas::Context::ContractError.new(
            ::Sebas::Context::ERROR_INVALID_INPUT,
            "compactor input exceeds #{MAX_COMPACTOR_MESSAGES} messages")
        end
        scope = input.scope
        JSON::Any.new({
          "contract_version"   => JSON::Any.new(CONTRACT_VERSION.to_i64),
          "scope"              => scope ? scope_json(scope) : JSON::Any.new(nil),
          "messages"           => JSON::Any.new(messages.map { |message| transcript_json(message) }),
          "source_message_ids" => JSON::Any.new(input.source_message_ids.map { |id| JSON::Any.new(id) }),
          "range_size"         => JSON::Any.new(messages.size.to_i64),
          "budget"             => budget_json(input.budget),
        } of String => JSON::Any)
      end

      def context_json(scope : ::Sebas::Context::TrustedScope, plugin_id : String) : JSON::Any
        host = {} of String => JSON::Any
        host["agent_id"] = JSON::Any.new(scope.agent_id)
        host["session_key"] = JSON::Any.new(scope.session_key)
        if account = scope.account_id
          host["account_id"] = JSON::Any.new(account)
        end
        host["plugin_id"] = JSON::Any.new(plugin_id)
        JSON::Any.new(host)
      end

      # 插件唯一的检索入口：宿主 capability `context.retrieval`；请求只带
      # query/limit，结果由宿主以 items/ok/error_code 结构化返回，不抛异常
      # 泄漏查询或后端错误文本。
      def decode_builder_output(value : JSON::Any?) : ::Sebas::Context::ContextBuilderOutput
        obj = require_object(value, "context.build output")
        reject_unknown_keys(obj, BUILDER_OUTPUT_KEYS, "context.build output")
        raw_messages = obj["messages"]?
        messages_json = raw_messages ? raw_messages.as_a? : nil
        unless messages_json
          raise invalid_output("context.build output.messages must be an array")
        end
        if messages_json.size > MAX_BUILDER_MESSAGES
          raise invalid_output("context.build output exceeds #{MAX_BUILDER_MESSAGES} messages")
        end
        messages = messages_json.map { |item| decode_context_message(item) }
        refs = if raw_refs = obj["referenced_memory_ids"]?
                 decode_string_array(raw_refs, "referenced_memory_ids")
               else
                 [] of String
               end
        diagnostics = decode_builder_diagnostics(obj["diagnostics"]?)
        ::Sebas::Context::ContextBuilderOutput.new(messages, refs, diagnostics)
      end

      def decode_compactor_output(value : JSON::Any?, plugin_id : String,
                                  plugin_version : String) : ::Sebas::Context::SessionCompactorOutput
        obj = require_object(value, "context.compact output")
        reject_unknown_keys(obj, COMPACTOR_OUTPUT_KEYS, "context.compact output")
        summary = require_string(obj["summary"]?, "context.compact output.summary")
        if summary.bytesize > MAX_SUMMARY_BYTES
          raise invalid_output("context.compact output.summary exceeds #{MAX_SUMMARY_BYTES} bytes")
        end
        boundary_obj = require_object(obj["retention_boundary"]?, "retention_boundary")
        reject_unknown_keys(boundary_obj, RETENTION_KEYS, "retention_boundary")
        boundary = ::Sebas::Context::RetentionBoundary.new(
          first_retained_message_id: optional_string(boundary_obj["first_retained_message_id"]?,
            "retention_boundary.first_retained_message_id"),
          retained_messages: nonneg_int32(boundary_obj["retained_messages"]?,
            "retention_boundary.retained_messages"),
          dropped_messages: nonneg_int32(boundary_obj["dropped_messages"]?,
            "retention_boundary.dropped_messages"),
        )
        source_ids = decode_string_array(require_key(obj, "source_message_ids"),
          "source_message_ids")
        audit_obj : Hash(String, JSON::Any)? = nil
        if raw_audit = obj["audit"]?
          audit = require_object(raw_audit, "audit")
          reject_unknown_keys(audit, AUDIT_KEYS, "audit")
          audit_obj = audit
        end
        summary_version = pick_string(obj, audit_obj, "summary_version", required: true) || raise invalid_output("summary_version is required")
        estimated = pick_optional_int32(obj, audit_obj, "estimated_tokens")
        source_hash = pick_optional_string(obj, audit_obj, "source_hash")
        audit = ::Sebas::Context::CompactionAudit.new(
          summary_version,
          plugin_id: plugin_id,
          plugin_version: plugin_version,
          estimated_tokens: estimated,
          source_hash: source_hash,
        )
        ::Sebas::Context::SessionCompactorOutput.new(summary, boundary, source_ids, audit)
      end

      def invalid_output(message : String) : ::Sebas::Context::ContractError
        ::Sebas::Context::ContractError.new(::Sebas::Context::ERROR_INVALID_OUTPUT, message)
      end

      private def scope_json(scope : ::Sebas::Context::TrustedScope) : JSON::Any
        JSON::Any.new({
          "session_key" => JSON::Any.new(scope.session_key),
          "agent_id"    => JSON::Any.new(scope.agent_id),
          "account_id"  => nullable_string(scope.account_id),
          "run_id"      => nullable_string(scope.run_id),
          "fork_id"     => nullable_string(scope.fork_id),
          "turn_id"     => nullable_string(scope.turn_id),
        } of String => JSON::Any)
      end

      private def transcript_json(message : ::Sebas::Context::TranscriptMessage) : JSON::Any
        JSON::Any.new({
          "id"         => JSON::Any.new(message.id),
          "role"       => JSON::Any.new(message.role),
          "content"    => JSON::Any.new(message.content),
          "seq"        => nullable_int64(message.seq),
          "created_at" => nullable_string(message.created_at),
        } of String => JSON::Any)
      end

      private def memory_json(entry : ::Sebas::Context::MemoryEntryView) : JSON::Any
        JSON::Any.new({
          "id"      => JSON::Any.new(entry.id),
          "kind"    => JSON::Any.new(entry.kind),
          "content" => JSON::Any.new(entry.content),
          "source"  => nullable_string(entry.source),
          "tags"    => JSON::Any.new(entry.tags.map { |tag| JSON::Any.new(tag) }),
        } of String => JSON::Any)
      end

      private def context_message_json(message : ::Sebas::Context::ContextMessage) : JSON::Any
        JSON::Any.new({
          "role"               => JSON::Any.new(message.role),
          "content"            => JSON::Any.new(message.content),
          "message_id"         => nullable_string(message.message_id),
          "source_message_ids" => JSON::Any.new(message.source_message_ids.map { |id| JSON::Any.new(id) }),
          "mandatory"          => JSON::Any.new(message.mandatory?),
          "segment"            => nullable_string(message.segment),
        } of String => JSON::Any)
      end

      private def model_json(model : ::Sebas::Context::ModelContext) : JSON::Any
        JSON::Any.new({
          "provider"       => nullable_string(model.provider),
          "model"          => JSON::Any.new(model.model),
          "context_window" => nullable_int(model.context_window),
        } of String => JSON::Any)
      end

      private def budget_json(budget : ::Sebas::Context::TokenBudget) : JSON::Any
        JSON::Any.new({
          "max_tokens"             => JSON::Any.new(budget.max_tokens.to_i64),
          "reserved_output_tokens" => JSON::Any.new(budget.reserved_output_tokens.to_i64),
          "available_tokens"       => JSON::Any.new(budget.available_tokens.to_i64),
        } of String => JSON::Any)
      end

      private def decode_context_message(value : JSON::Any) : ::Sebas::Context::ContextMessage
        obj = require_object(value, "message")
        reject_unknown_keys(obj, MESSAGE_KEYS, "message")
        role = require_string(obj["role"]?, "message.role")
        unless ::Sebas::Context::MESSAGE_ROLES.includes?(role)
          raise invalid_output("message.role must be one of #{::Sebas::Context::MESSAGE_ROLES.join(", ")}")
        end
        content = require_string(obj["content"]?, "message.content")
        if content.bytesize > MAX_MESSAGE_BYTES
          raise invalid_output("message.content exceeds #{MAX_MESSAGE_BYTES} bytes")
        end
        message_id = optional_nonempty_string(obj["message_id"]?, "message.message_id")
        source_ids = if raw_ids = obj["source_message_ids"]?
                       decode_string_array(raw_ids, "message.source_message_ids")
                     else
                       [] of String
                     end
        mandatory = false
        if raw_mandatory = obj["mandatory"]?
          parsed = raw_mandatory.as_bool?
          if parsed.nil?
            raise invalid_output("message.mandatory must be a boolean")
          else
            mandatory = parsed
          end
        end
        segment = optional_nonempty_string(obj["segment"]?, "message.segment")
        if segment && !::Sebas::Context::MANDATORY_SEGMENT_KINDS.includes?(segment)
          raise invalid_output("message.segment is not a mandatory segment kind")
        end
        ::Sebas::Context::ContextMessage.new(
          role, content, message_id: message_id, source_message_ids: source_ids,
          mandatory: mandatory, segment: segment)
      end

      private def decode_builder_diagnostics(value : JSON::Any?) : ::Sebas::Context::ContextDiagnostics
        return ::Sebas::Context::ContextDiagnostics.new unless value
        obj = require_object(value, "diagnostics")
        reject_unknown_keys(obj, DIAGNOSTIC_KEYS, "diagnostics")
        estimated : Int32? = nil
        if raw = obj["estimated_tokens"]?
          estimated = nonneg_int32(raw, "diagnostics.estimated_tokens")
        end
        if raw_warnings = obj["warnings"]?
          warnings = raw_warnings.as_a?
          unless warnings
            raise invalid_output("diagnostics.warnings must be an array")
          end
          if warnings.size > MAX_DIAGNOSTIC_WARNINGS
            raise invalid_output("diagnostics.warnings exceeds #{MAX_DIAGNOSTIC_WARNINGS} entries")
          end
          warnings.each do |warning|
            text = warning.as_s?
            unless text && text.bytesize <= MAX_TEXT_ENTRY_BYTES
              raise invalid_output("diagnostics.warnings entries must be bounded strings")
            end
          end
        end
        ::Sebas::Context::ContextDiagnostics.new(estimated_tokens: estimated)
      end

      private def pick_string(obj : Hash(String, JSON::Any),
                              audit : Hash(String, JSON::Any)?, key : String,
                              required : Bool = false) : String?
        selected = obj[key]?
        if selected.nil? && audit
          selected = audit[key]?
        end
        unless selected
          if required
            raise invalid_output("#{key} is required")
          end
          return
        end
        value = selected.as_s?
        if value.nil? || value.strip.empty? || value.bytesize > MAX_TEXT_ENTRY_BYTES
          raise invalid_output("#{key} must be a non-empty bounded string")
        end
        value
      end

      private def pick_optional_string(obj : Hash(String, JSON::Any),
                                       audit : Hash(String, JSON::Any)?,
                                       key : String) : String?
        selected = obj[key]?
        if selected.nil? && audit
          selected = audit[key]?
        end
        return unless selected
        text = selected.as_s?
        unless text && text.bytesize <= MAX_TEXT_ENTRY_BYTES
          raise invalid_output("#{key} must be a bounded string")
        end
        text
      end

      private def pick_optional_int32(obj : Hash(String, JSON::Any),
                                      audit : Hash(String, JSON::Any)?,
                                      key : String) : Int32?
        selected = obj[key]?
        if selected.nil? && audit
          selected = audit[key]?
        end
        return unless selected
        nonneg_int32(selected, key)
      end

      private def require_key(obj : Hash(String, JSON::Any), key : String) : JSON::Any
        value = obj[key]?
        raise invalid_output("missing required field '#{key}'") unless value
        value
      end

      private def require_object(value : JSON::Any?, label : String) : Hash(String, JSON::Any)
        obj = value ? value.as_h? : nil
        raise invalid_output("#{label} must be an object") unless obj
        obj
      end

      private def reject_unknown_keys(obj : Hash(String, JSON::Any),
                                      allowed : Array(String), label : String) : Nil
        obj.each_key do |key|
          unless allowed.includes?(key)
            raise invalid_output("#{label} contains unknown field '#{key}'")
          end
        end
      end

      private def require_string(value : JSON::Any?, label : String) : String
        text = value ? value.as_s? : nil
        raise invalid_output("#{label} must be a string") unless text
        text
      end

      private def optional_string(value : JSON::Any?, label : String) : String?
        return unless value
        parsed = value.as_s?
        if parsed.nil? && !value.raw.nil?
          raise invalid_output("#{label} must be a string or null")
        end
        parsed
      end

      private def optional_nonempty_string(value : JSON::Any?, label : String) : String?
        text = optional_string(value, label)
        if text && text.strip.empty?
          raise invalid_output("#{label} must not be empty")
        end
        text
      end

      private def decode_string_array(value : JSON::Any, label : String) : Array(String)
        array = value.as_a?
        raise invalid_output("#{label} must be an array of strings") unless array
        if array.size > MAX_TEXT_LIST_ENTRIES
          raise invalid_output("#{label} exceeds #{MAX_TEXT_LIST_ENTRIES} entries")
        end
        array.map do |item|
          text = item.as_s?
          if text.nil? || text.strip.empty? || text.bytesize > MAX_TEXT_ENTRY_BYTES
            raise invalid_output("#{label} entries must be non-empty bounded strings")
          end
          text
        end
      end

      private def nonneg_int32(value : JSON::Any?, label : String) : Int32
        raw = value ? value.as_i64? : nil
        raise invalid_output("#{label} must be a non-negative integer") unless raw
        if raw < 0 || raw > Int32::MAX
          raise invalid_output("#{label} must be within non-negative Int32 range")
        end
        raw.to_i32
      end

      private def nullable_string(value : String?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end

      private def nullable_int(value : Int32?) : JSON::Any
        value ? JSON::Any.new(value.to_i64) : JSON::Any.new(nil)
      end

      private def nullable_int64(value : Int64?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end
    end
  end
end
