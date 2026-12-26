# frozen_string_literal: true

require "./compactor"
require "./token_estimate"
require "../lifecycle/lifecycle"
require "../../platform/store/topic_segment_store"

# 共用封口过程（M11.6-WP2 #981，契约 compaction-token-trigger.md §4.3/§4.5；
# M11.7-WP2 #1213 增小段阈值入参，run 终态成为第四路调用方）：
# 闲置封口、turn 边界 token 触发、`/new` 与 run 终态收敛到同一段代码——
# `CompactionRunner#run(compactor, session_key, transcript)` → commit 回调
# `Lifecycle::Store#seal_segment(session_key, anchor, TopicSegmentSummary)`。
# runner / compactor 仍由 gateway 的 `wire_compaction` 装配、热更新复用。
#
# 竞态兜底（契约 §4.5，不加封口在途互斥）：调用方传入读快照时的 open 段；
# 压缩调用在途期间若另一路已封口并开了新段，提交前复核当前 open 段仍是同一段，
# 否则抛 `SealConflict`（runner 跳过 `compact.after`），由调用方按失败口径 warn、
# 段保持 open。既有锚点校验（StoreError）仍是第二道兜底。
module Sebas
  module Sessions
    module Compaction
      module SegmentSealer
        class SealConflict < ::Exception
        end

        # 压缩并封口。transcript 为空或无 runner/compactor 时按既有 `/new` 口径
        # 只封段、不调 LLM；min_tokens 非空且原文估算低于阈值时同样直接封段、
        # 不调压缩器（M11.7 run 终态小段口径；既有三路传 nil 语义不变）。
        # 返回封口结果（无 open 段返回 nil）；失败抛异常，异常向上传给调用方
        # （runner 保证不写 `session.compact.after`）。
        def self.seal(store : ::Sebas::Platform::Store::Store,
                      lifecycle : Lifecycle::Store,
                      runner : CompactionRunner?,
                      compactor : SessionCompactor?,
                      session_key : String,
                      open : ::Sebas::Platform::Store::TopicSegment,
                      anchor : Int64,
                      transcript : Array(String),
                      min_tokens : Int32? = nil,
                      source : String = "unknown", event_id : String? = nil) : ::Sebas::Platform::Store::TopicSegmentSeal?
          ensure_open_unchanged!(store, session_key, open)
          if transcript.empty? || small_segment?(transcript, min_tokens) || runner.nil? || compactor.nil?
            return lifecycle.seal_segment(session_key, anchor, source: source, event_id: event_id)
          end

          sealed = nil.as(::Sebas::Platform::Store::TopicSegmentSeal?)
          runner.run(compactor, session_key, transcript) do |result|
            ensure_open_unchanged!(store, session_key, open)
            sealed = lifecycle.seal_segment(session_key, anchor,
              ::Sebas::Platform::Store::TopicSegmentSummary.new(result.summary, result.summary_tokens),
              source: source, event_id: event_id)
          end
          sealed
        end

        private def self.small_segment?(transcript : Array(String), min_tokens : Int32?) : Bool
          return false unless threshold = min_tokens
          TokenEstimate.estimate(transcript) < threshold.to_i64
        end

        private def self.ensure_open_unchanged!(store : ::Sebas::Platform::Store::Store,
                                                session_key : String,
                                                snapshot : ::Sebas::Platform::Store::TopicSegment) : Nil
          current = store.open_topic_segment(session_key)
          return if current && current.segment_id == snapshot.segment_id
          raise SealConflict.new("话题段已在封口在途期间变更（session=#{session_key} " \
                                 "snapshot=#{snapshot.segment_id} current=#{current.try(&.segment_id) || "none"}）")
        end
      end
    end
  end
end
