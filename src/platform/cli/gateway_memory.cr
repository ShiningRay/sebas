# frozen_string_literal: true

require "../../agents/memory/history"
require "../../agents/memory/notes"
require "../../agents/memory/notes_watcher"

module Sebas
  module Platform
    module CLI
      # 记忆层 gateway 装配（M11.3-WP3 #958，契约 §4.3 / §4.4 / E8-E10）：
      # - 启动回填每日笔记 FTS5 + 运行期目录 watch；
      # - turn 收尾异步追加 HISTORY.md（与技能沉淀同一收尾点；fork_child 跳过）。
      module GatewayMemory
        Log = Sebas::Log.for("gateway.memory")

        @memory_notes_watcher : ::Sebas::Agents::Memory::NotesWatcher? = nil

        def start_memory_notes : Nil
          begin
            ::Sebas::Agents::Memory::Notes.backfill(
              @store, @data_dir / "agents", Config::CURRENT.get.agents.keys)
          rescue ex : ::Exception
            Log.warn(exception: ex) { "memory notes backfill failed at gateway start" }
          end
          watcher = ::Sebas::Agents::Memory::NotesWatcher.new(
            @store, @data_dir / "agents", -> { Config::CURRENT.get.agents.keys }, 500.milliseconds)
          begin
            watcher.start
          rescue ex : ::Exception
            Log.warn(exception: ex) { "memory notes watcher failed to start" }
          end
          @memory_notes_watcher = watcher
        end

        def stop_memory_notes : Nil
          @memory_notes_watcher.try(&.stop)
          @memory_notes_watcher = nil
        end

        # turn 收尾：只记当前 user 行与 agent 终答，tool/system 行不入 HISTORY。
        # fork_child 会话不记（lifecycle kind 优先；旧/未登记会话按 channel=fork 兜底）。
        private def after_turn_history(session_key : String, agent_name : String,
                                       reply : String) : Nil
          if row = @lifecycle_store.get(session_key)
            return if row.kind == "fork_child"
          end
          parts = session_key.split(':', 5)
          return if parts[3]? == "fork"

          settings = ::Sebas::Agents::Memory::Settings.resolve(
            Config::CURRENT.get, agent_name).history
          rows = @store.transcripts(session_key)
          last_user = rows.reverse.find { |transcript_row| transcript_row.role == "user" }
          user_text = last_user.try(&.content) || ""
          agent_dir = @data_dir / "agents" / agent_name
          spawn(name: "sebas-memory-history") do
            ::Sebas::Agents::Memory::History.append(
              agent_dir, session_key, user_text, reply, settings, Time.utc)
          rescue ex : ::Exception
            Log.warn(exception: ex) { "memory history append failed (agent=#{agent_name})" }
          end
        end
      end
    end
  end
end
