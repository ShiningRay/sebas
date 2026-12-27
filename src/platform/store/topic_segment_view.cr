# frozen_string_literal: true

# 话题段取数共用原语（M12.10-WP1 #1168，契约 session-segment-view.md §4.3）。
#
# 模型工具（`session.topics` / `session.topic_read`）与管理面（`sessions.segments` /
# `sessions.read segment_seq`）共用同一份段列表、段定位与段内原文范围夹取逻辑：
# - sealed 段取 transcripts.id ∈ [first_transcript_id, last_transcript_id]；
# - open 段无尾（last_transcript_id 恒 0 哨兵），取 id ≥ first_transcript_id；
# - 游标低于段首时夹到段首前一位，防止更早段原文混入；游标高于段尾自然取空。
#
# 权限不在此层：模型工具的 `scope_denied` 与管理面的 token 闸各自在调用边界判定。
module Sebas
  module Platform
    module Store
      module TopicSegmentView
        record Listing, sealed : Array(TopicSegment), open : TopicSegment?

        # 段列表：sealed 段按 seq 倒序（最多 limit 个），open 段另取（不受 limit 影响）。
        def self.list(store : Store, session_key : String, limit : Int32) : Listing
          Listing.new(store.sealed_topic_segments(session_key, limit), store.open_topic_segment(session_key))
        end

        # 按会话内 seq 定位段（sealed/open 均可；不存在返回 nil）。
        def self.find(store : Store, session_key : String, seq : Int32) : TopicSegment?
          store.topic_segment(session_key, seq)
        end

        # 段内全部原文（id 升序）：sealed 夹到 [first, last]，open 取首之后全部。
        def self.transcripts_in_segment(store : Store, session_key : String, segment : TopicSegment) : Array(TranscriptRow)
          floor = segment.first_transcript_id - 1
          rows = store.transcripts(session_key, floor)
          segment.status == "sealed" ? rows.select { |row| row.id <= segment.last_transcript_id } : rows
        end

        # 段范围夹取后再应用 after_cursor（id > cursor）；游标低于段首时按段首夹取，
        # 高于段尾时返回空数组。先段范围、后游标的优先级由本函数固定。
        def self.transcripts_after(store : Store, session_key : String, segment : TopicSegment,
                                   after_cursor : Int64?) : Array(TranscriptRow)
          floor = segment.first_transcript_id - 1
          lower = after_cursor.nil? || after_cursor < floor ? floor : after_cursor
          rows = store.transcripts(session_key, lower)
          segment.status == "sealed" ? rows.select { |row| row.id <= segment.last_transcript_id } : rows
        end

        # 段条目数：max(0, last - first + 1)（空 sealed 段 first-1 锚点 → 0）。
        def self.transcript_count(segment : TopicSegment) : Int64
          Math.max(0_i64, segment.last_transcript_id - segment.first_transcript_id + 1)
        end
      end
    end
  end
end
