# frozen_string_literal: true

require "./context_compactor_support"

module Sebas
  module Context
    class CompactionRuntime
      Log = ::Sebas::Log.for("agents.context.compaction")

      getter settings : Settings::Resolved
      getter snapshot : CompactorSnapshot
      getter timeout : ::Time::Span?
      getter store : ::Sebas::Platform::Store::Store?
      getter max_summary_chars : Int32

      def initialize(@settings : Settings::Resolved, @snapshot : CompactorSnapshot,
                     @fallback_compactor : SessionCompactor? = nil,
                     @timeout : ::Time::Span? = nil,
                     @store : ::Sebas::Platform::Store::Store? = nil,
                     @max_summary_chars : Int32 = MAX_COMPACTION_SUMMARY_CHARS)
      end

      def self.builtin(legacy : ::Sebas::Sessions::Compaction::SessionCompactor,
                       summary_version : String? = nil, on_error : String = ON_ERROR_FAIL_CLOSED,
                       budget_tokens : Int32 = 0, timeout : ::Time::Span? = nil,
                       store : ::Sebas::Platform::Store::Store? = nil) : CompactionRuntime
        adapter = BuiltinCompactor.new(legacy, summary_version)
        settings = Settings::Resolved.new(BUILTIN, BUILTIN, on_error, budget_tokens)
        new(settings, CompactorSnapshot.builtin(adapter, adapter.summary_version),
          nil, timeout, store)
      end

      def self.resolve(config : ::Sebas::Platform::Config::Config, agent_id : String,
                       legacy : ::Sebas::Sessions::Compaction::SessionCompactor? = nil,
                       resolver : Proc(String, CompactorSnapshot)? = nil,
                       summary_version : String? = nil, timeout : ::Time::Span? = nil,
                       store : ::Sebas::Platform::Store::Store? = nil) : CompactionRuntime
        settings = Settings.resolve(config, agent_id)
        builtin_adapter = legacy ? BuiltinCompactor.new(legacy, summary_version) : nil
        if settings.builtin_compactor?
          snapshot = if adapter = builtin_adapter
                       CompactorSnapshot.builtin(adapter, adapter.summary_version)
                     else
                       CompactorSnapshot.unavailable("builtin", "builtin compactor unavailable")
                     end
          return new(settings, snapshot, nil, timeout, store)
        end
        plugin_id = settings.compactor_plugin_id || "invalid"
        snapshot = if resolver
                     begin
                       resolver.call(plugin_id)
                     rescue
                       CompactorSnapshot.unavailable(plugin_id, "session compactor resolver failed")
                     end
                   else
                     CompactorSnapshot.unavailable(plugin_id)
                   end
        fallback = settings.fallback_to_builtin? ? builtin_adapter : nil
        new(settings, snapshot, fallback, timeout, store)
      end

      # ameba:disable Metrics/CyclomaticComplexity — 校验/失败分类/一次有界回退/审计统一路径
      def run(input : SessionCompactorInput,
              task : CompactionTask = CompactionTask.new("")) : CompactionOutcome
        session_key = task.session_key.strip.empty? ? (input.scope.try(&.session_key) || "") : task.session_key
        agent_id = task.agent_id || input.scope.try(&.agent_id) || CompactionSupport.agent_of(session_key)
        begin
          input.validate!
        rescue ex : ContractError
          return finalize_failure(input, task, session_key, agent_id, "", nil,
            ex.code, ex.message, ex.code, ex.message, false)
        rescue ex
          return finalize_failure(input, task, session_key, agent_id, "", nil,
            ERROR_INVALID_INPUT, ex.message, ERROR_INVALID_INPUT, ex.message, false)
        end
        source_hash = CompactionSupport.source_hash(input)
        previous = session_key.empty? ? nil : @store.try(&.latest_sealed_summary_hash(session_key))
        primary_code, primary_message = begin
          output = execute(@snapshot, input)
          validated = validate_output!(input, output, @snapshot, source_hash)
          return success_outcome(input, task, session_key, agent_id, validated, @snapshot,
            source_hash, previous, false, nil)
        rescue ex : AttemptFailure
          {ex.code, ex.original_message || ex.message}
        end
        if @settings.fallback_to_builtin? && !@snapshot.builtin? && (fallback = @fallback_compactor)
          fallback_version = fallback.is_a?(BuiltinCompactor) ? fallback.summary_version : "builtin"
          fallback_snapshot = CompactorSnapshot.builtin(fallback, fallback_version)
          begin
            output = execute(fallback_snapshot, input)
            validated = validate_output!(input, output, fallback_snapshot, source_hash)
            outcome = success_outcome(input, task, session_key, agent_id, validated,
              fallback_snapshot, source_hash, previous, true, primary_code)
            log_fallback(outcome)
            return outcome
          rescue ex : AttemptFailure
            final_code = ex.code
            final_message = ex.original_message || ex.message
            return finalize_failure(input, task, session_key, agent_id, source_hash, previous,
              primary_code, primary_message, final_code, final_message, true)
          end
        end
        finalize_failure(input, task, session_key, agent_id, source_hash, previous,
          primary_code, primary_message, primary_code, primary_message, false)
      end

      private class AttemptFailure < ::Exception
        getter code : String
        getter original_message : String?

        def initialize(@code : String, original_message : String? = nil)
          @original_message = original_message
          super(original_message || @code)
        end
      end

      private def execute(snapshot : CompactorSnapshot,
                          input : SessionCompactorInput) : SessionCompactorOutput
        if snapshot.ok? && (compactor = snapshot.compactor)
          return invoke(compactor, input)
        end
        raise AttemptFailure.new(snapshot.error_code || ERROR_CONTRACT_UNAVAILABLE,
          snapshot.error_message || "session compactor unavailable")
      rescue ex : AttemptFailure
        raise ex
      rescue ex : ContractError
        raise AttemptFailure.new(ex.code, ex.message)
      rescue ex : CompactionTimeoutError
        raise AttemptFailure.new(ERROR_COMPACTION_TIMEOUT, ex.message)
      rescue ex : ::Exception
        raise AttemptFailure.new(ERROR_COMPACTION_FAILED, ex.message || ex.class.name)
      end

      private def invoke(compactor : SessionCompactor,
                         input : SessionCompactorInput) : SessionCompactorOutput
        limit = @timeout
        return compactor.compact(input) unless limit
        channel = Channel(SessionCompactorOutput | ::Exception).new(1)
        spawn do
          channel.send(compactor.compact(input))
        rescue ex : ::Exception
          channel.send(ex)
        end
        select
        when value = channel.receive
          raise value if value.is_a?(::Exception)
          value.as(SessionCompactorOutput)
        when timeout(limit)
          raise CompactionTimeoutError.new("session compactor timed out after #{limit}")
        end
      end

      # ameba:disable Metrics/CyclomaticComplexity — 宿主校验逐项 fail-closed（schema/大小/预算/来源/身份）
      private def validate_output!(input : SessionCompactorInput,
                                   output : SessionCompactorOutput,
                                   snapshot : CompactorSnapshot,
                                   host_source_hash : String) : SessionCompactorOutput
        begin
          Context.validate_compaction_output!(input, output)
        rescue ex : ContractError
          raise AttemptFailure.new(ex.code, ex.message)
        end
        summary = output.summary
        if summary.size > @max_summary_chars
          raise AttemptFailure.new(ERROR_INVALID_OUTPUT,
            "compaction summary exceeds max #{@max_summary_chars} chars")
        end
        host_tokens = TokenEstimate.estimate(summary)
        if input.budget.max_tokens > 0 && host_tokens > input.budget.available_tokens.to_i64
          raise AttemptFailure.new(ERROR_BUDGET_EXCEEDED,
            "compaction summary exceeds host budget: estimated=#{host_tokens} " \
            "available=#{input.budget.available_tokens}")
        end
        audit = output.audit
        if supplied = audit.plugin_id
          unless supplied.strip.empty?
            unless snapshot.plugin_id == supplied
              raise AttemptFailure.new(ERROR_AUTHORITY_VIOLATION,
                "compaction plugin_id '#{supplied}' does not match snapshot")
            end
          end
        end
        if supplied_version = audit.plugin_version
          unless supplied_version.strip.empty?
            if expected = snapshot.version
              unless expected == supplied_version || snapshot.builtin?
                raise AttemptFailure.new(ERROR_AUTHORITY_VIOLATION,
                  "compaction plugin_version '#{supplied_version}' does not match snapshot")
              end
            end
          end
        end
        if supplied_hash = audit.source_hash
          unless supplied_hash.strip.empty? || supplied_hash == host_source_hash
            raise AttemptFailure.new(ERROR_SOURCE_MISMATCH,
              "compaction source_hash does not match host source hash")
          end
        end
        if retained_id = output.retention_boundary.first_retained_message_id
          unless input.source_message_ids.includes?(retained_id)
            raise AttemptFailure.new(ERROR_SOURCE_MISMATCH,
              "compaction first_retained_message_id '#{retained_id}' is not in source range")
          end
        end
        effective_plugin_version = snapshot.plugin_id ? snapshot.version : audit.plugin_version
        effective_audit = CompactionAudit.new(
          audit.summary_version.strip,
          audit.plugin_id || snapshot.plugin_id,
          audit.plugin_version || effective_plugin_version,
          audit.estimated_tokens || host_tokens.to_i32,
          host_source_hash)
        SessionCompactorOutput.new(summary, output.retention_boundary,
          output.source_message_ids, effective_audit)
      end

      private def success_outcome(input : SessionCompactorInput, task : CompactionTask,
                                  session_key : String, agent_id : String,
                                  output : SessionCompactorOutput, snapshot : CompactorSnapshot,
                                  source_hash : String, previous : String?,
                                  fallback_used : Bool,
                                  primary_code : String?) : CompactionOutcome
        summary_hash = CompactionSupport.summary_hash(output.summary)
        source_ids = input.source_message_ids
        first_source = source_ids.first?
        last_source = source_ids.last?
        tokens = output.audit.estimated_tokens || TokenEstimate.estimate(output.summary).to_i32
        status = fallback_used ? "fallback" : "success"
        audit = compaction_audit_json(session_key, agent_id, task, status, snapshot,
          output, summary_hash, source_hash, previous, first_source, last_source, tokens,
          input.budget.max_tokens, fallback_used, primary_code, nil)
        record = compaction_audit_record(session_key, agent_id, task, status, snapshot,
          output, summary_hash, source_hash, previous, first_source, last_source, tokens,
          input.budget.max_tokens, fallback_used, primary_code, nil, audit)
        CompactionOutcome.new(output, nil, nil, fallback_used, primary_code,
          snapshot.id, snapshot.version, snapshot.plugin_id,
          snapshot.plugin_id ? (snapshot.version || output.audit.plugin_version) : output.audit.plugin_version,
          summary_hash, source_hash, previous, first_source, last_source, audit, record)
      end

      private def finalize_failure(input : SessionCompactorInput, task : CompactionTask,
                                   session_key : String, agent_id : String,
                                   source_hash : String, previous : String?,
                                   primary_code : String?, primary_message : String?,
                                   error_code : String, error_message : String?,
                                   fallback_used : Bool) : CompactionOutcome
        audit = compaction_audit_json(session_key, agent_id, task, "failed", @snapshot,
          nil, nil, source_hash.empty? ? nil : source_hash, previous, nil, nil, nil,
          input.budget.max_tokens, fallback_used, primary_code, error_code)
        record = compaction_audit_record(session_key, agent_id, task, "failed", @snapshot,
          nil, nil, source_hash.empty? ? nil : source_hash, previous, nil, nil, nil,
          input.budget.max_tokens, fallback_used, primary_code, error_code, audit)
        outcome = CompactionOutcome.new(nil, error_code, error_message || error_code,
          fallback_used, primary_code, @snapshot.id, @snapshot.version,
          @snapshot.plugin_id, @snapshot.version, nil,
          source_hash.empty? ? nil : source_hash, previous, nil, nil, audit, record)
        log_failure(outcome)
        begin
          @store.try(&.record_compaction_audit(record))
        rescue ex
          Log.warn { "compaction audit persist failed: #{ex.class.name}" }
        end
        outcome
      end

      private def compaction_audit_json(session_key : String, agent_id : String,
                                        task : CompactionTask, status : String,
                                        snapshot : CompactorSnapshot, output : SessionCompactorOutput?,
                                        summary_hash : String?, source_hash : String?,
                                        previous : String?, first_source : String?,
                                        last_source : String?, tokens : Int32?,
                                        budget_tokens : Int32, fallback_used : Bool,
                                        primary_code : String?, error_code : String?) \
         : Hash(String, JSON::Any)
          boundary = output.try(&.retention_boundary)
          fields = {
            "event"                   => JSON::Any.new("compaction"),
            "status"                  => JSON::Any.new(status),
            "session_key"             => JSON::Any.new(session_key),
            "agent_id"                => JSON::Any.new(agent_id),
            "segment_id"              => nullable(task.segment_id),
            "anchor"                  => nullable_int(task.anchor),
            "source"                  => JSON::Any.new(task.source),
            "event_id"                => nullable(task.event_id),
            "compactor"               => JSON::Any.new(snapshot.id),
            "compactor_version"       => nullable(snapshot.version),
            "plugin_id"               => nullable(snapshot.plugin_id),
            "plugin_version"          => nullable(snapshot.plugin_id ? snapshot.version : output.try(&.audit.plugin_version)),
            "fallback_used"           => JSON::Any.new(fallback_used),
            "primary_error_code"      => nullable(primary_code),
            "error_code"              => nullable(error_code),
            "summary_version"         => nullable(output.try(&.audit.summary_version)),
            "summary_hash"            => nullable(summary_hash),
            "source_hash"             => nullable(source_hash),
            "previous_summary_hash"   => nullable(previous),
            "source_first_message_id" => nullable(first_source),
            "source_last_message_id"  => nullable(last_source),
            "source_message_ids"      => JSON::Any.new(output ? output.source_message_ids.map { |id| JSON::Any.new(id) } : [] of JSON::Any),
            "retention_boundary"      => boundary ? JSON::Any.new({
              "first_retained_message_id" => nullable(boundary.first_retained_message_id),
              "retained_messages"         => JSON::Any.new(boundary.retained_messages.to_i64),
              "dropped_messages"          => JSON::Any.new(boundary.dropped_messages.to_i64),
            } of String => JSON::Any) : JSON::Any.new(nil),
            "estimated_tokens" => tokens ? JSON::Any.new(tokens.to_i64) : JSON::Any.new(nil),
            "budget_tokens"    => JSON::Any.new(budget_tokens.to_i64),
            "on_error"         => JSON::Any.new(@settings.on_error),
          }
          fields
        end

      private def compaction_audit_record(session_key : String, agent_id : String,
                                          task : CompactionTask, status : String,
                                          snapshot : CompactorSnapshot,
                                          output : SessionCompactorOutput?,
                                          summary_hash : String?, source_hash : String?,
                                          previous : String?, first_source : String?,
                                          last_source : String?, tokens : Int32?,
                                          budget_tokens : Int32, fallback_used : Bool,
                                          primary_code : String?, error_code : String?,
                                          audit : Hash(String, JSON::Any)) \
         : ::Sebas::Platform::Store::CompactionAuditRecord
          boundary = output.try(&.retention_boundary)
          audit_json = audit.to_json
          audit_id = Digest::SHA256.hexdigest([
            session_key, task.segment_id || "", (task.anchor || 0_i64).to_s, status,
            summary_hash || "", source_hash || "", error_code || "", primary_code || "",
            snapshot.id, fallback_used ? "1" : "0",
          ].join("|"))
          ::Sebas::Platform::Store::CompactionAuditRecord.new(
            audit_id: audit_id,
            session_key: session_key,
            agent_id: agent_id,
            segment_id: task.segment_id,
            anchor: task.anchor,
            source: task.source,
            event_id: task.event_id,
            status: status,
            compactor_id: snapshot.id,
            compactor_version: snapshot.version,
            plugin_id: snapshot.plugin_id,
            plugin_version: snapshot.plugin_id ? snapshot.version : output.try(&.audit.plugin_version),
            fallback_used: fallback_used,
            primary_error_code: primary_code,
            error_code: error_code,
            summary_version: output.try(&.audit.summary_version),
            summary_hash: summary_hash,
            source_hash: source_hash,
            previous_summary_hash: previous,
            source_first_message_id: first_source,
            source_last_message_id: last_source,
            source_message_ids: output ? output.source_message_ids.to_json : nil,
            retention_boundary: boundary ? {
              "first_retained_message_id" => boundary.first_retained_message_id,
              "retained_messages"         => boundary.retained_messages,
              "dropped_messages"          => boundary.dropped_messages,
            }.to_json : nil,
            estimated_tokens: tokens,
            budget_tokens: budget_tokens,
            audit_json: audit_json,
            created_at: "")
        end

      private def nullable(value : String?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end

      private def nullable_int(value : Int64?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end

      private def log_fallback(outcome : CompactionOutcome) : Nil
        Log.warn { "audit: compaction fallback #{outcome.audit.to_json}" }
      end

      private def log_failure(outcome : CompactionOutcome) : Nil
        Log.error { "audit: compaction failure #{outcome.audit.to_json}" }
      end
    end
  end
end
