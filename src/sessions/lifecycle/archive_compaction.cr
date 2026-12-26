# frozen_string_literal: true

require "../compaction/context_compactor"
require "../compaction/context_compactor_runner"
require "../../agents/context/contract"
require "../../agents/context/token_budget"
require "../../agents/context/settings"
require "../../platform/store/store"

# 归档前压缩（M12.7-WP4 #1157）：转写 → Context::CompactionRuntime（builtin 适配旧
# compactor）→ 摘要转写行 + 压缩审计同事务落库；hook_bus observe 由
# CompactionRunner#run_compaction 真实派发。compactor 未装配 = 跳过（无假 hook）。
module Sebas
  module Sessions
    module Lifecycle
      module ArchiveCompaction
        private def run_compaction_on_archive(session_key : String) : Nil
          runner = @compaction_runner
          compactor = @session_compactor
          return unless runner && compactor
          begin
            rows = @store.transcripts(session_key)
            return if rows.empty?
            adapter = ::Sebas::Context::BuiltinCompactor.new(compactor)
            settings = ::Sebas::Context::Settings::Resolved.new(
              ::Sebas::Context::BUILTIN, ::Sebas::Context::BUILTIN,
              ::Sebas::Context::ON_ERROR_FAIL_CLOSED, 0)
            runtime = ::Sebas::Context::CompactionRuntime.new(settings,
              ::Sebas::Context::CompactorSnapshot.builtin(adapter, adapter.summary_version),
              nil, nil, @store)
            messages = rows.map do |row|
              ::Sebas::Context::TranscriptMessage.new(row.id.to_s,
                transcript_role(row.role), row.content)
            end
            scope = ::Sebas::Context::TrustedScope.new(session_key,
              ::Sebas::Context::CompactionSupport.agent_of(session_key), turn_id: nil)
            input = ::Sebas::Context::SessionCompactorInput.new(
              ::Sebas::Context::MessageRange.new(messages),
              ::Sebas::Context::TokenBudget.new, scope)
            task = ::Sebas::Context::CompactionTask.new(session_key,
              agent_id: scope.agent_id, source: "archive")
            runner.run_compaction(runtime, input, task) do |outcome|
              if record = outcome.audit_record
                @store.append_compaction_transcript(session_key, outcome.summary, record)
              else
                @store.append_transcript(session_key, "compaction", outcome.summary)
              end
            end
          rescue ex
            Log.warn(exception: ex) { "compaction on archive failed (session=#{session_key}); archiving continues" }
          end
        end

        private def transcript_role(role : String) : String
          case role
          when "agent"                               then "assistant"
          when "system", "user", "assistant", "tool" then role
          else                                            "user"
          end
        end
      end
    end
  end
end
