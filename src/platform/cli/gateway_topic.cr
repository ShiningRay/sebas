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

        # N（prefix_segments，契约 §7.2）随 WP2 #540 接线：继承链 gateway.compaction →
        # agents.<id>.compaction，默认 3。每 turn 取 CURRENT 快照（§11.2④）。
        private def turn_history(session_key : String, window : Int32, agent_name : String) : Array(Providers::Message)
          kind = @lifecycle_store.get(session_key).try(&.kind) || "user"
          prefix_segments = Sessions::Compaction::Settings.resolve(Config::CURRENT.get, agent_name).prefix_segments
          sealed = @store.sealed_topic_segments(session_key, prefix_segments)
          open = @store.open_topic_segment(session_key)
          rows = ::Sebas::Agents::TranscriptMessages.enrich(@store.transcripts(session_key), @store)
          TopicPrefix.build(kind, sealed, rows,
            open.try(&.first_transcript_id), window)
        end

        # turn 边界 token 触发（M11.6-WP2 #981，契约 §4.2/§4.3/§4.5）：
        # system 消息 + history 组装完成后、AgentRuntime#run 前同步判定；命中则用
        # 共用封口过程按 open 段倒数第二条锚点封口（末条触发消息进新段），成功后按
        # 新状态重取 history。每个 turn 边界至多触发一次；封口后仍超阈值只记 warn。
        # 失败（压缩器抛错、封口 StoreError/SealConflict）warn：段未变按未封口前缀
        # 继续；竞态中另一路已封口则按新状态取 history（不重复摘要）。
        private def token_trigger_messages(agent_name : String, agent : Config::AgentConfig,
                                           session_key : String, registry : Tools::Registry,
                                           front_desk : Bool, config_snapshot : Config::Config,
                                           history : Array(Providers::Message),
                                           window : Int32) : Array(Providers::Message)
          system_prompt = turn_system_prompt(registry, agent_name, agent, front_desk, session_key, config_snapshot)
          messages = [Providers::Message.new("system", system_prompt)] + history
          config = Config::CURRENT.get
          settings = Sessions::Compaction::Settings.resolve(config, agent_name)
          kind = @lifecycle_store.get(session_key).try(&.kind) || "user"
          open = @store.open_topic_segment(session_key)
          return messages unless open
          rows = @store.transcripts(session_key, open.first_transcript_id - 1)
          # 校准样本（M11.6-WP3 #982）：本会话最近一次有效样本；模型不一致或无样本按 1。
          calibration = usage_samples.get(session_key, agent.model)
          decision = Sessions::Compaction::TokenTrigger.evaluate(
            kind, messages, open, rows, settings, calibration, agent.model)
          return messages unless decision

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
          return messages if !sealed_ok && current_open.try(&.segment_id) == open.segment_id

          # 封口成功，或竞态中另一路已封口：按新状态重取 history
          # （摘要列表含新封段，open 段只剩触发消息）。
          new_messages = [Providers::Message.new("system", system_prompt)] +
                         turn_history(session_key, window, agent_name)
          if sealed_ok && Sessions::Compaction::TokenTrigger.over_threshold?(
               new_messages, settings, calibration, agent.model)
            estimate = Sessions::Compaction::TokenEstimate.estimate_messages(new_messages)
            Log.warn do
              "token trigger: prefix still over threshold after seal (session=#{session_key} " \
              "estimate=#{estimate} threshold=#{settings.token_threshold_tokens})"
            end
          end
          new_messages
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
