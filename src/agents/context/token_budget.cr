require "json"
require "set"
require "./contract"
require "../../sessions/compaction/token_estimate"

# 宿主统一 token 估算与预算策略（M12.7-WP2 #1155，契约 pluggable-context-management.md §6）：
# - 唯一口径沿用既有启发式：CJK 字符（ord >= 0x2E80）按 1 token，其余按 4 字符 ≈ 1 token
#   向上取整（委托 Sessions::Compaction::TokenEstimate；与 RequestMetrics/IdleSealer 同口径）；
# - 插件给出的 estimated_tokens 只作为 advisory 记录，宿主在 HostBudget#finalize! 中重算并
#   最终校验：超预算按可选消息从旧到新截断，宿主不可删段/ReAct/当前输入不可删；仍超预算则
#   fail-closed 拒绝（ContractError budget_exceeded）；
# - 诊断只保留预算/估算/建议值/截断范围/记忆标识与安全元数据，不复制消息正文或插件任意 metadata。
module Sebas
  module Context
    module TokenEstimate
      extend self
      CJK_START = ::Sebas::Sessions::Compaction::TokenEstimate::CJK_START

      def estimate(text : String) : Int64
        ::Sebas::Sessions::Compaction::TokenEstimate.estimate(text)
      end

      def estimate(texts : Array(String)) : Int64
        ::Sebas::Sessions::Compaction::TokenEstimate.estimate(texts)
      end

      def estimate_texts(texts : Array(String)) : Int64
        estimate(texts)
      end

      def estimate_context_message(message : ContextMessage) : Int64
        estimate(message.content)
      end

      def estimate_messages(messages : Array(ContextMessage)) : Int64
        messages.sum { |message| estimate_context_message(message) }
      end

      def estimate_mandatory_segments(segments : Array(MandatorySegment)) : Int64
        segments.sum { |segment| estimate(segment.content) }
      end

      def estimate_transcript(message : TranscriptMessage) : Int64
        estimate(message.content)
      end

      def clamp_int32(value : Int64) : Int32
        return Int32::MAX if value > Int32::MAX
        return 0 if value < 0
        value.to_i32
      end

      # 取估算 token 不超过 budget 的最长字符前缀（按字符边界，不拆多字节）。
      def prefix_within_budget(text : String, budget : Int32) : String
        return "" if budget <= 0
        cjk = 0
        other = 0
        count = 0
        text.each_char do |char|
          cjk_char = char.ord >= CJK_START
          next_cjk = cjk_char ? cjk + 1 : cjk
          next_other = cjk_char ? other : other + 1
          break if next_cjk + (next_other + 3) // 4 > budget
          cjk = next_cjk
          other = next_other
          count += 1
        end
        text[0, count]
      end
    end

    module Diagnostics
      extend self
      SAFE_METADATA_KEYS        = %w[estimator window window_limit builder source]
      MAX_METADATA_VALUE_LENGTH = 80

      # 仅保留宿主安全白名单键，并清洗控制字符与长度；不携带正文/凭据。
      def sanitize_metadata(metadata : Hash(String, String)) : Hash(String, String)
        sanitized = {} of String => String
        metadata.each do |key, value|
          next unless SAFE_METADATA_KEYS.includes?(key)
          clean = value.gsub(/[[:cntrl:]]/, " ").strip
          sanitized[key] = clean[0, MAX_METADATA_VALUE_LENGTH]
        end
        sanitized
      end

      # 供测试/审计使用的稳定安全投影：只含预算/估算/截断/记忆标识与安全元数据。
      def audit(output : ContextBuilderOutput) : Hash(String, JSON::Any)
        diagnostics = output.diagnostics
        truncation = diagnostics.truncation
        trunc_json = if range = truncation
                       JSON::Any.new({
                         "dropped_messages"    => JSON::Any.new(range.dropped_messages.to_i64),
                         "dropped_tokens"      => nullable_int(range.dropped_tokens),
                         "reason"              => nullable_string(range.reason),
                         "dropped_message_ids" => JSON::Any.new(range.dropped_message_ids.map { |id| JSON::Any.new(id) }),
                         "window_limit"        => nullable_int(range.window_limit),
                       } of String => JSON::Any)
                     else
                       JSON::Any.new(nil)
                     end
        metadata = {} of String => JSON::Any
        diagnostics.metadata.each { |key, value| metadata[key] = JSON::Any.new(value) }
        JSON::Any.new({
          "budget_tokens"         => JSON::Any.new(diagnostics.budget_tokens.to_i64),
          "estimated_tokens"      => nullable_int(diagnostics.estimated_tokens),
          "advisory_tokens"       => nullable_int(diagnostics.advisory_tokens),
          "truncated"             => JSON::Any.new(diagnostics.truncated?),
          "truncation"            => trunc_json,
          "fallback_used"         => JSON::Any.new(diagnostics.fallback_used?),
          "warnings"              => JSON::Any.new(diagnostics.warnings.map { |warning| JSON::Any.new(warning) }),
          "metadata"              => JSON::Any.new(metadata),
          "referenced_memory_ids" => JSON::Any.new(output.referenced_memory_ids.map { |id| JSON::Any.new(id) }),
        } of String => JSON::Any).as_h
      end

      private def nullable_int(value : Int32?) : JSON::Any
        value ? JSON::Any.new(value.to_i64) : JSON::Any.new(nil)
      end

      private def nullable_string(value : String?) : JSON::Any
        value ? JSON::Any.new(value) : JSON::Any.new(nil)
      end
    end

    module HostBudget
      extend self
      ADVISORY_WARNING    = "plugin advisory estimate superseded by host estimate"
      TRUNCATION_BUDGET   = "budget"
      TRUNCATION_WINDOW   = "window"
      TRUNCATION_COMBINED = "window+budget"

      def estimate(messages : Array(ContextMessage)) : Int64
        TokenEstimate.estimate_messages(messages)
      end

      # 宿主最终校验与规范化 ContextBuilder 输出：
      # - 保留插件 advisory 估算但绝不作为预算权威；
      # - 重算宿主估算；预算 > 0 时可从旧到新截断可选消息，宿主不可删段/ReAct/当前输入不可删；
      # - 截断仍超预算（或 allow_truncate=false）raise budget_exceeded；
      # - 丢弃插件任意 metadata/warnings，仅写安全白名单元数据并生成可审计 diagnostics。
      def finalize!(input : ContextBuilderInput, output : ContextBuilderOutput,
                    base_truncation : TruncationRange? = nil,
                    extra_metadata : Hash(String, String) = {} of String => String,
                    allow_truncate : Bool = true) : ContextBuilderOutput
        input.validate!
        output.diagnostics.validate!
        if output.diagnostics.truncated? && output.diagnostics.truncation.nil?
          raise ContractError.new(ERROR_INVALID_OUTPUT,
            "truncated diagnostics must carry a truncation range")
        end
        messages = output.messages
        Context.validate_host_preservation!(input, messages)
        Context.validate_memory_references!(input, output.referenced_memory_ids)
        advisory = output.diagnostics.estimated_tokens
        initial_estimate = estimate(messages)
        protected_indices = protected_indices(input, messages)
        final_messages = [] of ContextMessage
        final_estimate = initial_estimate
        dropped_count = 0_i64
        dropped_tokens = 0_i64
        dropped_ids = [] of String
        available = available_tokens(input)
        messages.each_with_index do |message, index|
          if over_budget?(final_estimate, input) && !protected_indices.includes?(index)
            unless allow_truncate
              raise_budget_exceeded(final_estimate, available)
            end
            tokens = TokenEstimate.estimate_context_message(message)
            final_estimate -= tokens
            dropped_count += 1
            dropped_tokens += tokens
            dropped_ids.concat(message_ids(message))
          else
            final_messages << message
          end
        end
        if over_budget?(final_estimate, input)
          raise_budget_exceeded(final_estimate, available)
        end
        truncation = merge_truncation(base_truncation, dropped_count, dropped_tokens, dropped_ids)
        warnings = [] of String
        if advisory && advisory.to_i64 != initial_estimate
          warnings << ADVISORY_WARNING
        end
        diagnostics = ContextDiagnostics.new(
          budget_tokens: input.budget.max_tokens,
          estimated_tokens: token_count(final_estimate),
          advisory_tokens: advisory,
          truncated: !truncation.nil?,
          truncation: truncation,
          warnings: warnings,
          fallback_used: output.diagnostics.fallback_used?,
          metadata: Diagnostics.sanitize_metadata(extra_metadata),
        )
        result = ContextBuilderOutput.new(final_messages, output.referenced_memory_ids, diagnostics)
        Context.validate_context_output!(input, result)
        result
      end

      # 宿主安全审计投影（只含预算/估算/截断/记忆标识）。
      def audit(output : ContextBuilderOutput) : Hash(String, JSON::Any)
        Diagnostics.audit(output)
      end

      private def available_tokens(input : ContextBuilderInput) : Int64
        input.budget.max_tokens > 0 ? input.budget.available_tokens.to_i64 : -1_i64
      end

      private def over_budget?(estimate : Int64, input : ContextBuilderInput) : Bool
        input.budget.max_tokens > 0 && estimate > input.budget.available_tokens.to_i64
      end

      private def raise_budget_exceeded(estimate : Int64, available : Int64) : NoReturn
        raise ContractError.new(ERROR_BUDGET_EXCEEDED,
          "context exceeds host token budget: estimated=#{estimate} available=#{available}")
      end

      private def token_count(estimate : Int64) : Int32
        if estimate > Int32::MAX
          raise ContractError.new(ERROR_BUDGET_EXCEEDED,
            "context token estimate #{estimate} exceeds supported diagnostics range")
        end
        estimate.to_i32
      end

      private def message_ids(message : ContextMessage) : Array(String)
        if id = message.message_id
          return [id] unless id.strip.empty?
        end
        message.source_message_ids.reject(&.strip.empty?)
      end

      private def current_input_matches?(content : String, current_input : String) : Bool
        content == current_input || content.ends_with?("\n#{current_input}")
      end

      # 不可删除集合：宿主 mandatory segments、ReAct 中间消息、当前输入及插件标记为 mandatory 的消息。
      def protected_indices(input : ContextBuilderInput, messages : Array(ContextMessage)) : Set(Int32)
        protected_set = Set(Int32).new
        cursor = 0
        expected = [] of Tuple(String, String)
        input.mandatory_segments.each { |segment| expected << {segment.role, segment.content} }
        input.react_messages.each { |message| expected << {message.role, message.content} }
        messages.each_with_index do |message, index|
          protected_set << index if message.mandatory? || !message.segment.nil?
          next if cursor >= expected.size
          role, content = expected[cursor]
          if message.role == role && message.content == content
            protected_set << index
            cursor += 1
          end
        end
        unless input.current_input.empty?
          match_index = nil
          messages.each_with_index do |message, index|
            if message.role == "user" && current_input_matches?(message.content, input.current_input)
              match_index = index
            end
          end
          protected_set << match_index if match_index
        end
        protected_set
      end

      private def merge_truncation(base : TruncationRange?,
                                   dropped_count : Int64,
                                   dropped_tokens : Int64,
                                   dropped_ids : Array(String)) : TruncationRange?
        return base if dropped_count == 0 && dropped_ids.empty?
        if base.nil?
          return TruncationRange.new(
            dropped_messages: dropped_count.to_i32,
            dropped_tokens: TokenEstimate.clamp_int32(dropped_tokens),
            reason: TRUNCATION_BUDGET,
            dropped_message_ids: dropped_ids,
          )
        end
        base_reason = base.reason || TRUNCATION_WINDOW
        reason = base_reason == TRUNCATION_WINDOW ? TRUNCATION_COMBINED : "#{base_reason}+#{TRUNCATION_BUDGET}"
        TruncationRange.new(
          dropped_messages: base.dropped_messages + dropped_count.to_i32,
          dropped_tokens: TokenEstimate.clamp_int32((base.dropped_tokens.try(&.to_i64) || 0_i64) + dropped_tokens),
          reason: reason,
          dropped_message_ids: base.dropped_message_ids + dropped_ids,
          window_limit: base.window_limit,
        )
      end
    end

    # 预算/诊断安全审计入口（P0 别名）。
    def self.audit_diagnostics(output : ContextBuilderOutput) : Hash(String, JSON::Any)
      Diagnostics.audit(output)
    end
  end
end
