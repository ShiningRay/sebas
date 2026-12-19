# frozen_string_literal: true

# 转录来源列（消息来源元数据）：transcripts 追加可空 source 列，承载转写行的
# 完整来源（Bus::MessageSource 的 JSON 文本）。
#
# 契约：
# - 正文列不改写：来源与正文分列，session.read / 管理面读到的仍是用户原话，
#   构造 provider 消息时才由来源渲染首行标记；
# - 存量行为 NULL：升级前写入的行按无来源处理（不加标记）；迁移 v20 首次应用时
#   对 role=user 且来源为空的行按五段会话键回填三元组（键即 admission 时的
#   路由结果，与写路径同源），幂等；
# - 读侧容错：source 列内容损坏不炸列表读取，按无来源处理并留 WARN。
module Sebas
  module Platform
    module Store
      # v20（来源元数据）：transcripts 追加 source TEXT（可空，JSON 文本）。
      TRANSCRIPT_SOURCE_SCHEMA_V20 = [
        "ALTER TABLE transcripts ADD COLUMN source TEXT",
      ]

      # Store include 本 module 获得来源回填（include 行在 store.cr class Store 内）。
      module TranscriptSourceStoreMethods
        # 存量回填（迁移 v20 首次应用时调用一次）：外部渠道会话里 role=user、来源
        # 为空的转写行，按会话键回填 channel / account / peer。内部渠道会话
        # （协作 / 分身 / 子任务 / hook）与非五段键不回填。返回回填行数。
        def backfill_transcript_sources : Int64
          keys = [] of String
          @db.query("SELECT DISTINCT session_key FROM transcripts WHERE role = 'user' AND source IS NULL") do |result_set|
            result_set.each { keys << result_set.read(String) }
          end
          updated = 0_i64
          return updated if keys.empty?
          @db.transaction do |tx|
            keys.each do |key|
              source = Bus::MessageSource.from_session_key(key)
              next unless source
              updated += tx.connection.exec(
                "UPDATE transcripts SET source = ? WHERE session_key = ? AND role = 'user' AND source IS NULL",
                source.to_json, key
              ).rows_affected
            end
          end
          updated
        end
      end
    end
  end
end
