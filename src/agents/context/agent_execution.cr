require "./turn_runtime"
require "./turn_audit"
require "../../providers/providers"
require "../../tools/executor"

# AgentRuntime 的 WP3 上下文模式执行分片（M12.7-WP3 #1156）：
# 每轮（首轮与每次 ReAct 迭代/轮数上限轮）经 Context::TurnRuntime 重算 messages，
# ReAct 中间消息由宿主作为不可删输入传给下一轮；llm.request.before 只允许观察，
# 尝试 message 改写时抛 authority_violation 由此处记录冲突并返回结构化错误。
module Sebas
  module Agents
    module AgentContextExecution
      # ameba:disable Metrics/CyclomaticComplexity
      private def run_rounds_context(session_key : String, turn : TurnContext,
                                     provider : Providers::Provider, executor : Tools::Executor,
                                     task_id : String?, event_id : String,
                                     collab_hops : Int64?, ctx : ::Sebas::Context::TurnRuntime) : String
        max_rounds = ::Sebas::Agents::AgentRuntime::MAX_TOOL_ROUNDS
        ledger = Tools::EffectsLedger.new
        react = [] of ::Sebas::Context::ContextMessage
        logical_round = 0
        (1..max_rounds).each do |round|
          return finish_stopped(task_id, round) if stop_requested?(session_key, turn)
          logical_round += 1
          built = if logical_round == 1 && (initial = @initial_context)
                    initial
                  else
                    ctx.build_round(react, logical_round)
                  end
          return context_failure_reply(built) unless built.ok?
          begin
            ::Sebas::Context::TurnAudit.record(@store, ctx, built, turn_id: turn.turn_id)
          rescue ex : ::Sebas::Context::ContractError
            return ::Sebas::Context::TurnRuntime.failure_reply(ex.code)
          end
          completion = context_llm_request(ctx, session_key, turn, provider, built.messages,
            round, logical_round)
          return completion if completion.is_a?(String)
          next if feedback_tool_unavailable_context(completion, session_key, react, task_id, round)
          if failure = completion_failure(completion, session_key, round)
            return failure
          end
          call = Providers::ToolCallParser.parse(completion.text)
          return finish_round(task_id, round, completion.text) if call.nil?

          react << ::Sebas::Context::ContextMessage.new(
            "assistant", completion.text,
            message_id: "react:r#{round}:assistant", mandatory: true)
          round_ctx = Tools::ToolContext.new(session_key, "", "#{event_id}:r#{round}", @store,
            ledger, @approvals, false, "deny", collab_hops, auto_deliver_final_reply: true)
          if stop_requested?(session_key, turn)
            @store.append_transcript(session_key, "tool", "#{call.tool}: cancelled (turn stopped)")
            return finish_stopped(task_id, round)
          end
          result = executor.run(call.tool, call.args, round_ctx)
          persist_turn_effects(task_id, ledger)
          outcome = result.ok? ? result.output : "error: #{result.error}"
          Log.info { "react round #{round}: #{call.tool} -> #{result.ok? ? "ok" : "failed"}" }
          @store.append_transcript(session_key, "tool", "#{call.tool}: #{outcome}")
          react << ::Sebas::Context::ContextMessage.new(
            "user", "tool result (#{call.tool}): #{outcome}",
            message_id: "react:r#{round}:tool", mandatory: true)
          steer_texts = @steer_drain.try(&.call(session_key, turn.turn_id, turn.generation)) || [] of String
          steer_texts.each_with_index do |text, index|
            react << ::Sebas::Context::ContextMessage.new(
              "user", text, message_id: "react:r#{round}:steer:#{index}", mandatory: true)
          end
          @store.checkpoint(task_id, round) if task_id
          return finish_stopped(task_id, round) if stop_requested?(session_key, turn)
        end
        limit_text = "tool round limit (#{max_rounds}) reached; give your final answer now without tool calls."
        react << ::Sebas::Context::ContextMessage.new(
          "user", limit_text, message_id: "react:limit", mandatory: true)
        logical_round += 1
        built = ctx.build_round(react, logical_round)
        return context_failure_reply(built) unless built.ok?
        final = context_llm_request(ctx, session_key, turn, provider, built.messages,
          max_rounds, logical_round)
        return final if final.is_a?(String)
        completion_failure(final, session_key, max_rounds) || final.text
      end

      private def context_llm_request(ctx : ::Sebas::Context::TurnRuntime,
                                      session_key : String, turn : TurnContext,
                                      provider : Providers::Provider,
                                      messages : Array(Providers::Message),
                                      attempt : Int32, logical_round : Int32) : Providers::Completion | String
        llm_request(session_key, turn, provider, messages, attempt, context_mode: true)
      rescue ex : ::Sebas::Context::ContractError
        ctx.record_request_conflict(logical_round, ex.code)
        ::Sebas::Context::TurnRuntime.failure_reply(ex.code)
      end

      private def context_failure_reply(built : ::Sebas::Context::BuiltRound) : String
        code = built.error_code || ::Sebas::Context::ERROR_CONTRACT_UNAVAILABLE
        ::Sebas::Context::TurnRuntime.failure_reply(code)
      end

      private def feedback_tool_unavailable_context(completion : Providers::Completion,
                                                    session_key : String,
                                                    react : Array(::Sebas::Context::ContextMessage),
                                                    task_id : String?, round : Int32) : Bool
        return false unless completion.ok? && Providers::ErrorText.tool_unavailable_content?(completion.text)
        Log.warn { "provider content requested an unavailable tool; fed back to model (session=#{session_key} round=#{round})" }
        react << ::Sebas::Context::ContextMessage.new(
          "assistant", completion.text,
          message_id: "react:r#{round}:unavailable:assistant", mandatory: true)
        react << ::Sebas::Context::ContextMessage.new(
          "user", Providers::ErrorText.tool_unavailable_feedback,
          message_id: "react:r#{round}:unavailable:feedback", mandatory: true)
        @store.append_transcript(session_key, "tool",
          "unavailable tool: model attempted a tool not offered in this session; not executed")
        @store.checkpoint(task_id, round) if task_id
        true
      end
    end
  end
end
