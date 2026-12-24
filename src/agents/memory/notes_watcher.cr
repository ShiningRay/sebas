# frozen_string_literal: true

require "digest/sha256"
require "set"
require "../../log"
require "./notes"

module Sebas
  module Agents
    module Memory
      # 运行期每日笔记目录 watch（M11.3-WP3 #958，契约 §4.4 / E9）：
      # 非递归扫描各 Agent 的 memory/，增、改、删同步 FTS5；轮询兜底跨平台一致。
      # 轮询只读取文件并比较 sha256，不改磁盘文件。
      class NotesWatcher
        Log = Sebas::Log.for("agents.memory.notes_watcher")

        getter agents_root : Path
        getter interval : Time::Span

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @agents_root : Path,
                       @agent_ids : Proc(Array(String)),
                       @interval : Time::Span = 2.seconds)
          @watching = Atomic(Bool).new(false)
          @snapshots = {} of String => Hash(String, String)
        end

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @agents_root : Path,
                       agent_ids : Array(String),
                       @interval : Time::Span = 2.seconds)
          @watching = Atomic(Bool).new(false)
          @snapshots = {} of String => Hash(String, String)
          fixed = agent_ids.dup
          @agent_ids = -> { fixed.dup }
        end

        def start : Nil
          return if @watching.get
          poll_once
          @watching.set(true)
          spawn(name: "sebas-memory-notes-watch") do
            while @watching.get
              sleep @interval
              break unless @watching.get
              begin
                poll_once
              rescue ex : ::Exception
                Log.warn(exception: ex) { "memory notes watch poll failed" }
              end
            end
          end
        end

        def stop : Nil
          @watching.set(false)
        end

        def watching? : Bool
          @watching.get
        end

        # 同步一次：可被测试直接调用，不依赖后台 fiber 调度。
        def poll_once : Nil
          ids = @agent_ids.call.uniq
          ids.each { |agent_id| sync_agent(agent_id) }
          (@snapshots.keys - ids).each do |agent_id|
            @store.memory_keys("note", "#{agent_id}:").each { |key| @store.delete_memory(key, "note") }
            @snapshots.delete(agent_id)
          end
        end

        private def sync_agent(agent_id : String) : Nil
          previous = @snapshots[agent_id]? || {} of String => String
          current = {} of String => String
          failed = Set(String).new
          dir = @agents_root / agent_id / NOTES_DIR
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
                failed << date
                next
              end
              digest = ::Digest::SHA256.hexdigest(content)
              current[date] = digest
              if previous[date]? != digest
                @store.index_memory("note", Notes.key(agent_id, date), content)
              end
            end
          end

          previous.each_key do |date|
            next if current.has_key?(date) || failed.includes?(date)
            @store.delete_memory(Notes.key(agent_id, date), "note")
          end
          prefix = "#{agent_id}:"
          @store.memory_keys("note", prefix).each do |key|
            date = key.starts_with?(prefix) ? key[prefix.size, key.size - prefix.size] : ""
            next if current.has_key?(date) || failed.includes?(date)
            @store.delete_memory(key, "note")
          end
          @snapshots[agent_id] = current
        end
      end
    end
  end
end
