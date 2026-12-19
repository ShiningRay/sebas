# frozen_string_literal: true

require "../../log"

# 转录来源列（消息来源元数据）：transcripts 追加可空 source 列，承载转写行的
# 完整来源（Bus::MessageSource 的 JSON 文本）。
#
# 契约：
# - 正文列不改写：来源与正文分列，session.read / 管理面读到的仍是用户原话，
#   构造 provider 消息时才由来源渲染首行标记；
# - 存量行为 NULL：升级前写入的行按无来源处理（不加标记）；迁移 v20 落地后对
#   role=user 且来源为空的行按五段会话键回填三元组（键即 admission 时的
#   路由结果，与写路径同源），幂等；
# - 回填可重入：完成标记与回填 UPDATE 同事务提交。迁移版本号先于回填落库，
#   两者之间崩溃或回填失败时「版本已记、回填未做」——标记缺失即未完成，
#   每次启动重试直到成功，失败只告警不阻断启动；
# - 读侧容错：source 列内容损坏不炸列表读取，按无来源处理并留 WARN。
module Sebas
  module Platform
    module Store
      # v20（来源元数据）：transcripts 追加 source TEXT（可空，JSON 文本）。
      TRANSCRIPT_SOURCE_SCHEMA_V20 = [
        "ALTER TABLE transcripts ADD COLUMN source TEXT",
      ]

      # 来源回填落到哪个 schema 版本之后（启动入口的版本闸）
      TRANSCRIPT_SOURCE_SCHEMA_VERSION = 20

      # 回填完成标记（memos 表键）：与回填 UPDATE 同事务提交。
      TRANSCRIPT_SOURCE_BACKFILL_MEMO = "migration:v20:transcript_source_backfill"

      # Store include 本 module 获得来源回填与 source 列读取（include 行在 store.cr
      # class Store 内）。
      module TranscriptSourceStoreMethods
        # 启动入口：schema 已到 v20 且完成标记未落时执行回填。失败只告警不阻断
        # 启动——回填只影响存量行的来源标记，标记未落，下次启动重试。
        # 返回本次回填行数；未执行（标记已落 / 版本未到）或失败返回 nil。
        def backfill_transcript_sources_if_due(schema_version : Int32) : Int64?
          return if schema_version < TRANSCRIPT_SOURCE_SCHEMA_VERSION
          return if memo_get(TRANSCRIPT_SOURCE_BACKFILL_MEMO)
          backfill_transcript_sources
        rescue ex : ::Exception
          Sebas::Log.warn(exception: ex) { "transcript source backfill failed; retried on next start" }
          nil
        end

        # 存量回填（幂等）：外部渠道会话里 role=user、来源为空的转写行，按会话键
        # 回填 channel / account / peer。内部渠道会话（协作 / 分身 / 子任务 / hook）
        # 与非五段键不回填。完成标记与 UPDATE 同事务提交。返回回填行数。
        def backfill_transcript_sources : Int64
          updated = 0_i64
          @db.transaction do |tx|
            conn = tx.connection
            keys = [] of String
            conn.query("SELECT DISTINCT session_key FROM transcripts WHERE role = 'user' AND source IS NULL") do |result_set|
              result_set.each { keys << result_set.read(String) }
            end
            keys.each do |key|
              source = Bus::MessageSource.from_session_key(key)
              next unless source
              updated += conn.exec(
                "UPDATE transcripts SET source = ? WHERE session_key = ? AND role = 'user' AND source IS NULL",
                source.to_json, key
              ).rows_affected
            end
            conn.exec("INSERT OR IGNORE INTO memos (key, value, created_at) VALUES (?, ?, ?)",
              TRANSCRIPT_SOURCE_BACKFILL_MEMO, "done", ::Time.utc.to_rfc3339)
          end
          updated
        end

        # source 列（JSON 文本）→ 完整来源；存量行为 NULL，内容损坏不炸读取——
        # 按无来源处理并留 WARN。
        private def read_source(result_set : ::DB::ResultSet) : Bus::MessageSource?
          raw = result_set.read(String?)
          return unless raw
          Bus::MessageSource.from_json(raw)
        rescue ex : ::JSON::ParseException | ::JSON::SerializableError
          Sebas::Log.warn { "transcript source unparsable, treated as absent: #{ex.message}" }
          nil
        end
      end
    end
  end
end
