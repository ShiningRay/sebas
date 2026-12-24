# frozen_string_literal: true

require "./segment_sealer"
require "./token_estimate"
require "../lifecycle/lifecycle"
require "../../platform/store/store"

# run 终态封口入口（M11.7-WP2 #1213，契约
# compaction-run-terminal-seal.md §4.4）：适用判定与配置快照由 gateway 回调
# 负责；本类按五步执行——无 open 段返回、空段跳过、低于 min_tokens 无摘要
# 直封、否则走共用压缩封口过程、锚点取快照最后一条原文 id。异常向上抛，
# 由终态出口调用方按失败口径只记 warn、段保持 open、不重试。
module Sebas
  module Sessions
    module Compaction
      class RunTerminalSealer
        record Result, outcome : String, segment_id : String?

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @lifecycle : Lifecycle::Store)
        end

        def seal(session_key : String, min_tokens : Int32,
                 runner : CompactionRunner?,
                 compactor : SessionCompactor?) : Result
          open = @store.open_topic_segment(session_key)
          return Result.new("no_open_segment", nil) if open.nil?

          rows = @store.transcripts(session_key, open.first_transcript_id - 1)
          return Result.new("empty_segment", open.segment_id) if rows.empty?

          anchor = rows.last.id
          transcript = rows.map(&.content)
          small = TokenEstimate.estimate(transcript) < min_tokens.to_i64
          sealed = SegmentSealer.seal(@store, @lifecycle, runner, compactor,
            session_key, open, anchor, transcript, min_tokens)
          return Result.new("no_open_segment", nil) if sealed.nil?

          Result.new(small ? "sealed_small" : "sealed", sealed.sealed.segment_id)
        end
      end
    end
  end
end
