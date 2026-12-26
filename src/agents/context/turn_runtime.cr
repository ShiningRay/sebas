require "json"
require "set"
require "../../log"
require "../../providers/providers"
require "./builtin_builder"
require "./contract"
require "./settings"
require "./token_budget"

# 每轮上下文接线运行时（M12.7-WP3 #1156，契约 §7 / §11 E7–E9）：
# - turn 首轮与每次 ReAct 迭代前调用解析后的 ContextBuilder（含 fallback 决策），
#   宿主重算预算/校验不可删段与当前输入，最后转成 Provider 实际 messages；
# - 同一 turn 固定配置/插件版本快照（TurnRuntime 在 turn 起始构造一次）；
# - 插件失败默认 fail-closed（结构化错误 + 审计日志），显式 on_error=builtin 时
#   只做一次有界内置回退，并在响应尾注、诊断 fallback_used 与审计日志可见；
# - 宿主强制段（system/identity/soul/memory/user/approval/security 与 sealed 话题摘要）
#   与 ReAct 中间消息不可被插件删除；日志/诊断不写消息正文或凭据。
module Sebas
  module Context
    record BuilderSnapshot,
      builder : ContextBuilder?,
      id : String,
      version : String? = nil,
      plugin_id : String? = nil,
      error_code : String? = nil,
      error_message : String? = nil do
      def ok? : Bool
        !builder.nil? && error_code.nil?
      end

      def builtin? : Bool
        plugin_id.nil? && id == BUILTIN
      end

      def self.builtin(builder : ContextBuilder) : BuilderSnapshot
        new(builder, BUILTIN, "builtin")
      end

      def self.plugin(plugin_id : String, builder : ContextBuilder,
                      version : String? = nil) : BuilderSnapshot
        new(builder, "#{PLUGIN_PREFIX}#{plugin_id}", version, plugin_id)
      end

      def self.unavailable(plugin_id : String,
                           message : String = "plugin context builder dispatch unavailable") : BuilderSnapshot
        new(nil, "#{PLUGIN_PREFIX}#{plugin_id}", nil, plugin_id, ERROR_CONTRACT_UNAVAILABLE, message)
      end
    end

    class BuiltRound
      getter messages : Array(Providers::Message)
      getter context_messages : Array(ContextMessage)
      getter output : ContextBuilderOutput?
      getter diagnostics : ContextDiagnostics?
      getter audit : Hash(String, JSON::Any)
      getter round : Int32
      getter error_code : String?
      getter primary_builder : String
      getter primary_version : String?
      getter used_builder : String
      getter used_version : String?
      getter? fallback_used : Bool
      getter? ok : Bool

      def initialize(@messages : Array(Providers::Message),
                     @output : ContextBuilderOutput?,
                     @diagnostics : ContextDiagnostics?,
                     @audit : Hash(String, JSON::Any),
                     @round : Int32,
                     @error_code : String?,
                     @primary_builder : String,
                     @primary_version : String?,
                     @used_builder : String,
                     @used_version : String?,
                     @fallback_used : Bool,
                     @ok : Bool,
                     @context_messages : Array(ContextMessage) = [] of ContextMessage)
      end

      def failure? : Bool
        !@ok
      end

      def self.success(round : Int32, messages : Array(Providers::Message),
                       output : ContextBuilderOutput, audit : Hash(String, JSON::Any),
                       snapshot : BuilderSnapshot) : BuiltRound
        new(messages, output, output.diagnostics, audit, round, nil,
          snapshot.id, snapshot.version, snapshot.id, snapshot.version, false, true,
          output.messages)
      end

      def self.fallback(round : Int32, messages : Array(Providers::Message),
                        output : ContextBuilderOutput, audit : Hash(String, JSON::Any),
                        snapshot : BuilderSnapshot, original_code : String) : BuiltRound
        new(messages, output, output.diagnostics, audit, round, original_code,
          snapshot.id, snapshot.version, BUILTIN, "builtin", true, true,
          output.messages)
      end

      def self.failure(round : Int32, code : String, audit : Hash(String, JSON::Any),
                       snapshot : BuilderSnapshot) : BuiltRound
        new([] of Providers::Message, nil, nil, audit, round, code,
          snapshot.id, snapshot.version, snapshot.id, snapshot.version, false, false)
      end
    end

    class TurnRuntime
      Log                      = ::Sebas::Log.for("agents.context.runtime")
      FAILURE_PREFIX           = "(context error: "
      FALLBACK_NOTICE_PREFIX   = "[context fallback: builtin after "
      REQUEST_CONFLICT_MESSAGE = "llm.request.before message mutation conflicts with ContextBuilder"

      getter scope : TrustedScope
      getter settings : Settings::Resolved
      getter snapshot : BuilderSnapshot
      getter history : TranscriptView
      getter memory : MemoryView
      getter model : ModelContext
      getter budget : TokenBudget
      getter history_window : Int32
      getter current_input : String
      getter mandatory_segments : Array(MandatorySegment)
      getter host_prompt_segments : Array(MandatorySegment)
      @host_prompt_keys : Set(Tuple(String, String))

      def initialize(@scope : TrustedScope, @settings : Settings::Resolved,
                     @snapshot : BuilderSnapshot,
                     mandatory_segments : Array(MandatorySegment),
                     host_prompt_segments : Array(MandatorySegment),
                     history : TranscriptView, memory : MemoryView,
                     @model : ModelContext, configured_budget : TokenBudget,
                     @history_window : Int32, @current_input : String)
        @mandatory_segments = mandatory_segments.dup
        @host_prompt_segments = host_prompt_segments.dup
        @history = TranscriptView.new(history.messages)
        @memory = MemoryView.new(memory.entries)
        @configured_budget = configured_budget
        @budget = adjusted_budget(configured_budget, @host_prompt_segments)
        @host_prompt_keys = @host_prompt_segments.map { |segment| {segment.role, segment.content} }.to_set
        @fallback_builder = BuiltinContextBuilder.new(window: @history_window)
        @primary_builtin = @snapshot.builtin?
        @fallback_used = false
        @fallback_code = nil
      end

      def self.failure_reply(code : String) : String
        "#{FAILURE_PREFIX}#{code})"
      end

      def self.failure_prefix : String
        FAILURE_PREFIX
      end

      def fallback_used? : Bool
        @fallback_used
      end

      def fallback_notice : String
        code = @fallback_code
        return "" unless @fallback_used && code
        "#{FALLBACK_NOTICE_PREFIX}#{code}]"
      end

      # 同一 turn 内 token 触发封口后仅替换历史/强制段；配置与插件版本快照保持不变。
      def with_topic_context(history : TranscriptView,
                             mandatory_segments : Array(MandatorySegment)) : TurnRuntime
        copy = TurnRuntime.new(@scope, @settings, @snapshot, mandatory_segments,
          @host_prompt_segments, history, @memory, @model, @configured_budget,
          @history_window, @current_input)
        copy.inherit_fallback!(@fallback_used, @fallback_code)
        copy
      end

      protected def inherit_fallback!(used : Bool, code : String?) : Nil
        @fallback_used = used
        @fallback_code = code
      end

      def build_round(react_messages : Array(ContextMessage), round : Int32) : BuiltRound
        input = ContextBuilderInput.new(
          @scope, @current_input,
          history: @history,
          memory: @memory,
          model: @model,
          budget: @budget,
          mandatory_segments: @mandatory_segments,
          react_messages: react_messages,
          round: round,
          history_window: @history_window,
        )
        primary_code = run_primary(input, round)
        return primary_code if primary_code.is_a?(BuiltRound)
        code = primary_code.as(String)
        if @settings.fallback_to_builtin? && !@primary_builtin
          return run_fallback(input, round, code)
        end
        fail_round(round, code, code, nil)
      end

      def record_request_conflict(round : Int32, code : String) : Nil
        audit = build_audit(nil, round, false, code, code, nil)
        audit["event"] = JSON::Any.new("context_request_conflict")
        audit["conflict"] = JSON::Any.new(REQUEST_CONFLICT_MESSAGE)
        Log.error { "audit: context request conflict #{audit.to_json}" }
      end

      private def run_primary(input : ContextBuilderInput, round : Int32) : BuiltRound | String
        output = normalize_primary(input)
        messages = convert_messages(output)
        check_provider_budget!(messages)
        audit = build_audit(output, round, false, nil, nil, nil)
        result = BuiltRound.success(round, messages, output, audit, @snapshot)
        log_success(result)
        result
      rescue ex : ContractError
        ex.code
      rescue
        ERROR_CONTRACT_UNAVAILABLE
      end

      private def run_fallback(input : ContextBuilderInput, round : Int32,
                               primary_code : String) : BuiltRound
        output = normalize_builtin(input, @fallback_builder)
        output = mark_fallback(output, primary_code)
        messages = convert_messages(output)
        check_provider_budget!(messages)
        audit = build_audit(output, round, true, primary_code, primary_code, nil)
        result = BuiltRound.fallback(round, messages, output, audit, @snapshot, primary_code)
        @fallback_used = true
        @fallback_code ||= primary_code
        log_fallback(result)
        result
      rescue ex : ContractError
        fail_round(round, ex.code, primary_code, ex.code)
      rescue
        fail_round(round, ERROR_CONTRACT_UNAVAILABLE, primary_code, ERROR_CONTRACT_UNAVAILABLE)
      end

      private def normalize_primary(input : ContextBuilderInput) : ContextBuilderOutput
        builder = @snapshot.builder
        unless builder
          code = @snapshot.error_code || ERROR_CONTRACT_UNAVAILABLE
          raise ContractError.new(code, @snapshot.error_message || "context builder unavailable")
        end
        if builder.is_a?(BuiltinContextBuilder)
          normalize_builtin(input, builder)
        else
          output = builder.build(input)
          normalized = HostBudget.finalize!(input, output, extra_metadata: {"builder" => @snapshot.id})
          ensure_current_input_preserved!(normalized)
          normalized
        end
      end

      private def normalize_builtin(input : ContextBuilderInput,
                                    builder : ContextBuilder) : ContextBuilderOutput
        output = builder.build(input)
        Context.validate_context_output!(input, output)
        ensure_current_input_preserved!(output)
        output
      end

      private def ensure_current_input_preserved!(output : ContextBuilderOutput) : Nil
        return if @current_input.empty?
        preserved = output.messages.any? do |message|
          message.role == "user" &&
            (message.content == @current_input || message.content.ends_with?("\n#{@current_input}"))
        end
        return if preserved
        raise ContractError.new(ERROR_AUTHORITY_VIOLATION,
          "latest user input was removed or modified by context builder")
      end

      private def mark_fallback(output : ContextBuilderOutput, code : String) : ContextBuilderOutput
        diag = output.diagnostics
        warnings = diag.warnings
        warning = "builtin fallback used after #{code}"
        warnings << warning unless warnings.includes?(warning)
        diagnostics = ContextDiagnostics.new(
          budget_tokens: diag.budget_tokens,
          estimated_tokens: diag.estimated_tokens,
          advisory_tokens: diag.advisory_tokens,
          truncated: diag.truncated?,
          truncation: diag.truncation,
          warnings: warnings,
          fallback_used: true,
          metadata: diag.metadata,
        )
        ContextBuilderOutput.new(output.messages, output.referenced_memory_ids, diagnostics)
      end

      private def convert_messages(output : ContextBuilderOutput) : Array(Providers::Message)
        result = [] of Providers::Message
        host_parts = [] of String
        output.messages.each do |message|
          if @host_prompt_keys.includes?({message.role, message.content})
            host_parts << message.content
          else
            append_host_prompt(result, host_parts)
            result << Providers::Message.new(provider_role(message.role), message.content)
          end
        end
        append_host_prompt(result, host_parts)
        result
      end

      private def append_host_prompt(result : Array(Providers::Message),
                                     host_parts : Array(String)) : Nil
        return if host_parts.empty?
        result << Providers::Message.new("system", host_parts.join("\n\n"))
        host_parts.clear
      end

      private def provider_role(role : String) : String
        role == "tool" ? "user" : role
      end

      private def check_provider_budget!(messages : Array(Providers::Message)) : Nil
        max_tokens = @configured_budget.max_tokens
        return if max_tokens <= 0
        estimate = messages.sum { |message| TokenEstimate.estimate(message.content) }
        return if estimate <= max_tokens.to_i64
        raise ContractError.new(ERROR_BUDGET_EXCEEDED,
          "context exceeds host budget after provider message assembly")
      end

      # 合并宿主强制段时 "\n\n" 连接符不在分段估算内；以 reserved_output_tokens
      # 预留该差额，保证宿主预算对 Segment 估算与 Provider 合并消息都成立。
      private def adjusted_budget(budget : TokenBudget,
                                  host_segments : Array(MandatorySegment)) : TokenBudget
        return budget if budget.max_tokens <= 0 || host_segments.size <= 1
        joined = host_segments.map(&.content).join("\n\n")
        merged_estimate = TokenEstimate.estimate(joined)
        segment_estimate = host_segments.sum { |segment| TokenEstimate.estimate(segment.content) }
        overhead = merged_estimate - segment_estimate
        return budget if overhead <= 0
        reserved = budget.reserved_output_tokens + TokenEstimate.clamp_int32(overhead)
        reserved = budget.max_tokens if reserved > budget.max_tokens
        TokenBudget.new(max_tokens: budget.max_tokens, reserved_output_tokens: reserved)
      end

      private def fail_round(round : Int32, code : String, primary_code : String,
                             fallback_code : String?) : BuiltRound
        audit = build_audit(nil, round, !fallback_code.nil?, primary_code, code, fallback_code)
        result = BuiltRound.failure(round, code, audit, @snapshot)
        log_failure(result)
        result
      end

      private def build_audit(output : ContextBuilderOutput?, round : Int32,
                              fallback_used : Bool, original_code : String?,
                              failure_code : String?, fallback_error : String?) : Hash(String, JSON::Any)
        audit = {} of String => JSON::Any
        audit["event"] = JSON::Any.new("context_round")
        audit["session_key"] = JSON::Any.new(@scope.session_key)
        audit["agent_id"] = JSON::Any.new(@scope.agent_id)
        audit["round"] = JSON::Any.new(round.to_i64)
        audit["builder"] = JSON::Any.new(@snapshot.id)
        audit["builder_version"] = nullable_json(@snapshot.version)
        audit["on_error"] = JSON::Any.new(@settings.on_error)
        audit["fallback_used"] = JSON::Any.new(fallback_used)
        audit["error_code"] = nullable_json(original_code || failure_code)
        if primary = original_code
          audit["primary_error_code"] = nullable_json(primary)
        end
        if failure = failure_code
          audit["failure_code"] = nullable_json(failure)
        end
        if fallback_code = fallback_error
          audit["fallback_error"] = nullable_json(fallback_code)
        end
        if built = output
          HostBudget.audit(built).each { |key, value| audit[key] = value }
        end
        audit
      end

      private def nullable_json(value : String?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end

      private def log_success(result : BuiltRound) : Nil
        Log.debug do
          "context round built round=#{result.round} builder=#{result.used_builder} " \
          "fallback=#{result.fallback_used?} estimated=#{result.diagnostics.try(&.estimated_tokens)}"
        end
      end

      private def log_fallback(result : BuiltRound) : Nil
        Log.warn { "audit: context fallback #{result.audit.to_json}" }
      end

      private def log_failure(result : BuiltRound) : Nil
        Log.error { "audit: context failure #{result.audit.to_json}" }
      end
    end
  end
end
