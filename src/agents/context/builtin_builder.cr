require "./contract"
require "./token_budget"
require "../../platform/config/schema"

# 内置默认 ContextBuilder（M12.7-WP2 #1155，契约 §6 / §11 E4–E5）：
# - 保持现有尾部窗口语义：历史按 `memory.window`（缺省 50）取最后 N 条，顺序/角色/来源
#   渲染与 TranscriptMessages 一致；window 截断由本层显式记录到诊断（dropped 数/tokens/ids），
#   不再是取数层 `.last(window)` 的无审计截断；
# - 宿主 mandatory segments 依输入顺序原样输出为 mandatory 消息；ReAct 中间消息原样保留；
#   当前输入若未包含在尾部历史中则以最后一条 user 消息补入，预算/窗口都不静默丢弃它；
# - 通过 HostBudget 统一估算、截断/拒绝与安全诊断，不信任/不消费插件 advisory 值；
# - 不执行 capability 检索（内置默认无外部检索），检索能力由 WP5 插件派发接入有界通道。
module Sebas
  module Context
    class BuiltinContextBuilder < ContextBuilder
      DEFAULT_WINDOW           = 50
      ESTIMATOR_NAME           = "conservative_v1"
      CURRENT_INPUT_MESSAGE_ID = "current_input"

      getter window : Int32
      getter? allow_budget_truncation : Bool
      getter? expand_window : Bool

      def self.default_window : Int32
        DEFAULT_WINDOW
      end

      # 与 Gateway turn_history 相同取值口：agents.<id>.memory.window，缺省 50。
      def self.window_for(config : ::Sebas::Platform::Config::Config, agent_id : String) : Int32
        window = config.agents[agent_id]?.try(&.memory).try(&.window) || DEFAULT_WINDOW
        validate_window!(window)
        window
      end

      def self.validate_window!(window : Int32) : Nil
        return if window >= 0
        raise ContractError.new(ERROR_INVALID_INPUT,
          "context history window must not be negative (got #{window})")
      end

      def self.build(input : ContextBuilderInput, window : Int32 = DEFAULT_WINDOW,
                     allow_budget_truncation : Bool = true) : ContextBuilderOutput
        new(window, allow_budget_truncation).build(input)
      end

      def self.from_config(config : ::Sebas::Platform::Config::Config,
                           agent_id : String) : BuiltinContextBuilder
        new(window_for(config, agent_id))
      end

      def initialize(@window : Int32 = DEFAULT_WINDOW,
                     @allow_budget_truncation : Bool = true,
                     @expand_window : Bool = false)
        BuiltinContextBuilder.validate_window!(@window)
      end

      def build(input : ContextBuilderInput) : ContextBuilderOutput
        input.validate!
        window = @window
        if history_window = input.history_window
          window = history_window
        end
        BuiltinContextBuilder.validate_window!(window)
        messages = [] of ContextMessage
        input.mandatory_segments.each do |segment|
          messages << mandatory_message(segment)
        end
        history = input.history.messages
        selection = if expandable?(input)
                      {selected: history.dup, dropped: [] of TranscriptMessage}
                    else
                      window_selection(history, window)
                    end
        selection[:selected].each do |row|
          messages << history_message(row)
        end
        append_current_input!(messages, input.current_input)
        input.react_messages.each do |message|
          messages << copy_message(message)
        end
        base_truncation = window_truncation(selection[:dropped], window)
        candidate = ContextBuilderOutput.new(
          messages,
          [] of String,
          ContextDiagnostics.new(budget_tokens: input.budget.max_tokens),
        )
        metadata = {
          "estimator" => ESTIMATOR_NAME,
          "window"    => window.to_s,
          "builder"   => BUILTIN,
        } of String => String
        HostBudget.finalize!(input, candidate, base_truncation, metadata, @allow_budget_truncation)
      end

      private def mandatory_message(segment : MandatorySegment) : ContextMessage
        ContextMessage.new(
          segment.role,
          segment.content,
          message_id: segment.message_id,
          source_message_ids: [] of String,
          mandatory: true,
          segment: segment.kind,
        )
      end

      private def history_message(row : TranscriptMessage) : ContextMessage
        ContextMessage.new(
          row.role,
          row.content,
          message_id: row.id,
          source_message_ids: [row.id],
        )
      end

      private def copy_message(message : ContextMessage) : ContextMessage
        ContextMessage.new(
          message.role,
          message.content,
          message_id: message.message_id,
          source_message_ids: message.source_message_ids,
          mandatory: message.mandatory?,
          segment: message.segment,
        )
      end

      private def window_selection(history : Array(TranscriptMessage), window : Int32) : NamedTuple(selected: Array(TranscriptMessage), dropped: Array(TranscriptMessage))
        if window == 0
          {selected: [] of TranscriptMessage, dropped: history.dup}
        elsif history.size > window
          {selected: history.last(window), dropped: history[0, history.size - window]}
        else
          {selected: history.dup, dropped: [] of TranscriptMessage}
        end
      end

      # 显式 history_window 始终是硬窗口；仅当调用方开启 expand_window 且宿主给了
      # 正预算时，取数边界返回的完整历史才交给预算层从旧到新裁剪（支持扩窗）。
      private def expandable?(input : ContextBuilderInput) : Bool
        @expand_window && input.history_window.nil? && input.budget.max_tokens > 0
      end

      private def window_truncation(dropped : Array(TranscriptMessage),
                                    window : Int32) : TruncationRange?
        return if dropped.empty?
        dropped_tokens = dropped.sum { |row| TokenEstimate.estimate_transcript(row) }
        TruncationRange.new(
          dropped_messages: dropped.size,
          dropped_tokens: TokenEstimate.clamp_int32(dropped_tokens),
          reason: HostBudget::TRUNCATION_WINDOW,
          dropped_message_ids: dropped.map(&.id),
          window_limit: window,
        )
      end

      # 当前输入若未被尾部历史/既有消息代表，则补一条 user 消息（不静默丢失）。
      # 与取数层渲染的带来源标记末行（`[source ...]\n<input>`）按后缀去重。
      private def append_current_input!(messages : Array(ContextMessage),
                                        current_input : String) : Nil
        return if current_input.empty?
        if last = messages.last?
          if last.role == "user" &&
             (last.content == current_input || last.content.ends_with?("\n#{current_input}"))
            return
          end
        end
        messages << ContextMessage.new(
          "user",
          current_input,
          message_id: CURRENT_INPUT_MESSAGE_ID,
          source_message_ids: [] of String,
        )
      end
    end

    alias BuiltinBuilder = BuiltinContextBuilder
  end
end
