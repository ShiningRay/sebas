# frozen_string_literal: true

require "./compactor"
require "./context_compactor"

module Sebas
  module Sessions
    module Compaction
      class CompactionRunner
        # 新契约压缩执行：before observe → runtime → 宿主 commit → after observe；
        # 失败/回退失败不触发 after（不伪报成功）。旧 run 保留兼容既有调用方。
        def run_compaction(runtime : ::Sebas::Context::CompactionRuntime,
                           input : ::Sebas::Context::SessionCompactorInput,
                           task : ::Sebas::Context::CompactionTask,
                           &commit : ::Sebas::Context::CompactionOutcome ->) : ::Sebas::Context::CompactionOutcome
          hook_bus.observe("session.compact.before", JSON.parse("{}"),
            JSON.parse(%({"session_key": #{task.session_key.to_json}})))
          outcome = runtime.run(input, task)
          unless outcome.ok?
            raise CompactionError.new(outcome.error_message || outcome.error_code || "compaction failed")
          end
          commit.call(outcome)
          summary = outcome.summary
          hook_bus.observe("session.compact.after", JSON.parse("{}"),
            JSON.parse(JSON.build do |json|
              json.object do
                json.field "session_key", task.session_key
                json.field "summary_tokens", outcome.summary_tokens || 0
                json.field "summary", summary[0, 400]
              end
            end), idempotency_key: "compact:#{task.session_key}")
          outcome
        end
      end
    end
  end
end
