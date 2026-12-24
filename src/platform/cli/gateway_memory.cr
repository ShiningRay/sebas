# frozen_string_literal: true

require "../../agents/memory/history"
require "../../agents/memory/notes"
require "../../agents/memory/notes_watcher"
require "../../agents/memory/consolidator"
require "../../sessions/search/transcript_indexer"

module Sebas
  module Platform
    module CLI
      # 记忆层 gateway 装配（M11.3-WP3 #958，契约 §4.3 / §4.4 / E8-E10）：
      # - 启动回填每日笔记 FTS5 + 运行期目录 watch；
      # - turn 收尾异步追加 HISTORY.md（与技能沉淀同一收尾点；fork_child 跳过）。
      module GatewayMemory
        Log = Sebas::Log.for("gateway.memory")

        @memory_notes_watcher : ::Sebas::Agents::Memory::NotesWatcher? = nil
        @memory_consolidator : ::Sebas::Agents::Memory::MemoryConsolidator? = nil
        @transcript_indexer : ::Sebas::Sessions::Search::TranscriptIndexer? = nil
        getter memory_consolidator : ::Sebas::Agents::Memory::MemoryConsolidator?
        getter transcript_indexer : ::Sebas::Sessions::Search::TranscriptIndexer?

        # reload 再装配复用同一实例（同 IdleSealer）；只更新 provider 解析闭包。
        def wire_memory_consolidator : Nil
          provider_for = ->(agent_id : String) {
            agent = @config.agents[agent_id]?
            raise "memory consolidation: unknown agent '#{agent_id}'" if agent.nil?
            @providers.for_agent(agent_id) { @provider_factory.call(agent, nil) }
          }
          if consolidator = @memory_consolidator
            consolidator.provider_for = provider_for
          else
            @memory_consolidator = ::Sebas::Agents::Memory::MemoryConsolidator.new(
              @store, @lifecycle_store, @data_dir / "agents", provider_for)
          end
        end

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

        # 会话全文检索后台索引器（M11.5-WP2 #972）：run 启动、shutdown 与
        # IdleSealer 一同停止；reload 再装配复用运行中的实例（不重建、不漏 stop）。
        # 索引器只依赖固定 @store，没有随配置热换的构造参数。
        def wire_transcript_indexer : Nil
          @transcript_indexer ||= ::Sebas::Sessions::Search::TranscriptIndexer.new(@store)
        end

        def start_transcript_indexer : Nil
          @transcript_indexer.try(&.start)
        end

        def stop_transcript_indexer : Nil
          @transcript_indexer.try(&.stop)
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
