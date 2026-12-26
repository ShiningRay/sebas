# turn 前缀组装（M4x-TopicSeg-WP3 #541，契约 §5；#163 的 400 行拆分同模式）：
# history = 最近 N 段摘要列表 + open 段原文（无 sealed / 分身退回现状）。
# turn 边界 token 触发（M11.6-WP2 #981，契约 compaction-token-trigger.md
# §4.2/§4.3/§4.5）的 gateway 薄封装也落在这里：messages 组装后、runtime.run 前。
# 本 module 由 Gateway include，方法直接访问宿主的 @store / @lifecycle_store。
require "../../agents/transcript_messages"
require "../../sessions/compaction/segment_sealer"
require "../../sessions/compaction/token_trigger"
require "./usage_calibration"

module Sebas
  module Platform
    module CLI
      module GatewayTopic
        Log = Sebas::Log.for("gateway")

        record TokenTriggerOutcome,
          changed : Bool,
          sealed_ok : Bool,
          settings : Sessions::Compaction::Settings::Resolved,
          calibration : Sessions::Compaction::TokenTrigger::Calibration?

        # turn 边界 token 触发（M11.6-WP2 #981，契约 §4.2/§4.3/§4.5）：
        # WP3 起 messages 由首轮 ContextBuilder 产出；命中则用共用封口过程按 open 段
        # 倒数第二条锚点封口（末条触发消息进新段），返回 changed 供调用方重建首轮上下文。
        # 每个 turn 边界至多触发一次；封口后仍超阈值由调用方只记 warn。失败
        # （压缩器抛错、封口 StoreError/SealConflict）warn：段未变按未封口前缀继续。
        private def apply_turn_boundary_token_trigger(agent_name : String, agent : Config::AgentConfig,
                                                      session_key : String, config : Config::Config,
                                                      messages : Array(Providers::Message)) : TokenTriggerOutcome
          settings = Sessions::Compaction::Settings.resolve(config, agent_name)
          kind = @lifecycle_store.get(session_key).try(&.kind) || "user"
          open = @store.open_topic_segment(session_key)
          calibration = usage_samples.get(session_key, agent.model)
          unchanged = TokenTriggerOutcome.new(false, false, settings, calibration)
          return unchanged unless open
          rows = @store.transcripts(session_key, open.first_transcript_id - 1)
          decision = Sessions::Compaction::TokenTrigger.evaluate(
            kind, messages, open, rows, settings, calibration, agent.model)
          return unchanged unless decision

          Log.info do
            "token trigger: seal at turn boundary (session=#{session_key} reason=token_threshold " \
            "anchor=#{decision.anchor} estimate=#{decision.estimate} calibrated=#{decision.calibrated.round(1)} " \
            "threshold=#{decision.threshold} min_tokens=#{decision.min_tokens} rows=#{rows.size})"
          end
          sealed_ok = false
          sealer = @idle_sealer
          begin
            outcome = Sessions::Compaction::SegmentSealer.seal(@store, @lifecycle_store,
              sealer.try(&.runner), sealer.try(&.compactor), session_key, open,
              decision.anchor, decision.transcript, nil)
            sealed_ok = !outcome.nil?
            if outcome
              Log.info do
                "turn-boundary seal committed segment #{outcome.sealed.segment_id} (session=#{session_key} anchor=#{decision.anchor})"
              end
            end
          rescue ex : ::Exception
            Log.warn(exception: ex) do
              "turn-boundary token trigger seal failed (session=#{session_key}); segment kept open"
            end
          end

          current_open = @store.open_topic_segment(session_key)
          changed = sealed_ok || current_open.try(&.segment_id) != open.segment_id
          TokenTriggerOutcome.new(changed, sealed_ok, settings, calibration)
        end

        # usage 校准样本表（M11.6-WP3 #982，不持久化；供观测/测试）。
        def usage_samples : UsageCalibration::Samples
          @usage_samples ||= UsageCalibration::Samples.new
        end

        # 装配 turn 级 usage 配对（#982，契约 §4.4）：turn 边界估算只捕获一次；
        # 备用模型接棒（fallback_count > 0）或模型不一致不更新样本。
        private def attach_usage_calibration(runtime : ::Sebas::Agents::AgentRuntime,
                                             messages : Array(::Sebas::Providers::Message),
                                             agent_model : String) : Nil
          estimate = ::Sebas::Sessions::Compaction::TokenEstimate.estimate_messages(messages)
          runtime.on_usage = ->(session : String, round : Int32, model : String, usage : ::Sebas::Providers::Usage) do
            if runtime.last_usage_fallback_count == 0
              usage_samples.record(session, round, model, usage, estimate, agent_model)
            end
            nil
          end
          nil
        end
      end
    end
  end
end
