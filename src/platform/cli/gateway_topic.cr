# turn 前缀组装（M4x-TopicSeg-WP3 #541，契约 §5；#163 的 400 行拆分同模式）：
# history = 最近 N 段摘要列表 + open 段原文（无 sealed / 分身退回现状）。
# 本 module 由 Gateway include，方法直接访问宿主的 @store / @lifecycle_store。
module Sebas
  module Platform
    module CLI
      module GatewayTopic
        # N（prefix_segments，契约 §7.2）随 WP2 #540 接线：继承链 gateway.compaction →
        # agents.<id>.compaction，默认 3。每 turn 取 CURRENT 快照（§11.2④）。
        private def turn_history(session_key : String, window : Int32, agent_name : String) : Array(Providers::Message)
          kind = @lifecycle_store.get(session_key).try(&.kind) || "user"
          prefix_segments = Sessions::Compaction::Settings.resolve(Config::CURRENT.get, agent_name).prefix_segments
          sealed = @store.sealed_topic_segments(session_key, prefix_segments)
          open = @store.open_topic_segment(session_key)
          TopicPrefix.build(kind, sealed, @store.transcripts(session_key),
            open.try(&.first_transcript_id), window)
        end
      end
    end
  end
end
