# frozen_string_literal: true

require "../../log"
require "../../platform/store/store"
require "./layer"

module Sebas
  module Agents
    module Memory
      # 每日笔记入 FTS5（M11.3-WP3 #958，契约 §4.4 / E9）：
      # kind=note、key=<agent_id>:<date>、正文为文件全文；回填用 memo 标记可重入，
      # 失败只告警不阻断启动。归属过滤在 memory.search 调用侧完成。
      module Notes
        Log           = Sebas::Log.for("agents.memory.notes")
        BACKFILL_MEMO = "memory:notes:backfill:v1"

        def self.key(agent_id : String, date : String) : String
          "#{agent_id}:#{date}"
        end

        def self.index_file(store : ::Sebas::Platform::Store::Store,
                            agent_id : String, date : String, path : Path | String) : Bool
          file = Path[path]
          unless File.file?(file)
            store.delete_memory(key(agent_id, date), "note")
            return false
          end
          store.index_memory("note", key(agent_id, date), File.read(file))
          true
        end

        def self.delete(store : ::Sebas::Platform::Store::Store,
                        agent_id : String, date : String) : Nil
          store.delete_memory(key(agent_id, date), "note")
        end

        # 扫描单个 Agent 的 memory/（非递归）：合法 YYYY-MM-DD.md 索引为 note，
        # 磁盘上已不存在的 note key 从索引删除。返回本次索引的文件数。
        def self.sync_agent(store : ::Sebas::Platform::Store::Store,
                            agents_root : Path, agent_id : String) : Int32
          dir = agents_root / agent_id / NOTES_DIR
          dates = [] of String
          count = 0
          if Dir.exists?(dir)
            Dir.children(dir).sort.each do |name|
              date = Memory.parse_note_filename(name)
              next unless date
              file = dir / name
              next unless File.file?(file)
              begin
                content = File.read(file)
              rescue ex : File::Error
                Log.warn(exception: ex) { "memory note unreadable (agent=#{agent_id} file=#{name})" }
                next
              end
              store.index_memory("note", key(agent_id, date), content)
              dates << date
              count += 1
            end
          end

          prefix = "#{agent_id}:"
          store.memory_keys("note", prefix).each do |existing|
            date = existing.starts_with?(prefix) ? existing[prefix.size, existing.size - prefix.size] : ""
            next if dates.includes?(date)
            store.delete_memory(existing, "note")
          end
          count
        end

        # 启动存量回填（memo 完成标记，可重入）：全部 Agent 扫描成功后才落标记；
        # 任一步失败只告警，下次启动重试。返回本次索引的笔记数。
        def self.backfill(store : ::Sebas::Platform::Store::Store,
                          agents_root : Path, agent_ids : Array(String),
                          memo_key : String = BACKFILL_MEMO) : Int32
          return 0 if store.memo_get(memo_key)
          indexed = 0
          agent_ids.uniq.each do |agent_id|
            indexed += sync_agent(store, agents_root, agent_id)
          end
          store.memo_put(memo_key, "done")
          indexed
        rescue ex : ::Exception
          Log.warn(exception: ex) { "memory notes backfill failed; retried on next start" }
          0
        end
      end
    end
  end
end
