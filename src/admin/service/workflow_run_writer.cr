require "json"
require "./result"
require "../../orchestration/engine"
require "../../orchestration/workflow_directory"
require "../../platform/config/loader"

# `workflows.run` 语义实现（手动立即运行，web 工作流页「立即运行」按钮后端）。
#
# 语义：按 id 取引擎已注册的 workflow，经 Engine#start 立即启动一次 run——
# ctx_session 沿 M9.6-WP4 单点派生（ctx_session_for，workflow.agent 优先）。
# event_id 口径与 webhook 同型：缺省一次性 `manual:<id>:<hex>`（一次调用一次
# 新 run）；显式传 event_id 时由 record_intent 幂等去重（重复调用不重跑，
# 回执 status=exists）。未注册两态分流：目录无 `<id>.yaml` 404；文件在但未
# 装载 409（reason 与 workflows.list directory.skipped 同词表）。成功启动记
# 账本 run.manual_started（operator 审计，与 runs.replay 同型闭包注入）。
module Sebas
  module Admin
    module Service
      class WorkflowRunWriter
        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @engine : ::Sebas::Orchestration::Engine, @data_dir : Path,
                       @ledger : (String, String, String -> Nil)? = nil)
        end

        def run(id : String, operator : String, event_id : String? = nil) : Result
          return Result.invalid("id is required") if id.strip.empty?
          workflow = @engine.workflows[id]?
          return not_loaded(id) if workflow.nil?

          final_event = event_id.try(&.strip).presence || "manual:#{id}:#{::Random::Secure.hex(8)}"
          started = @engine.start(workflow, final_event, ctx_session: @engine.ctx_session_for(workflow))
          run_id = "run:#{id}:#{final_event}"
          if started
            @ledger.try(&.call(run_id, "run.manual_started",
              %({"operator": #{operator.to_json}, "event_id": #{final_event.to_json}})))
          end
          Result.ok({
            "run_id"   => JSON::Any.new(run_id),
            "event_id" => JSON::Any.new(final_event),
            "status"   => JSON::Any.new(started ? "started" : "exists"),
          })
        end

        # 引擎未注册的两态分流（disabled/invalid 等原因词表与 list 的 skipped
        # 同源，均出自 WorkflowDirectory.scan）：文件不存在 404，存在未装载 409。
        # agent_ids / account_ids 取 Config::CURRENT（与 commands.workflows_list 同口径），
        # event 型 source 校验不误报——disabled 判定在 parse 之后、校验之前。
        private def not_loaded(id : String) : Result
          path = @data_dir / "workflows" / "#{id}.yaml"
          return Result.failure("workflow not found: #{id}", 404) unless File.exists?(path)
          config = ::Sebas::Platform::Config::CURRENT.get
          entry = ::Sebas::Orchestration::WorkflowDirectory.scan(
            @data_dir / "workflows", config.agents.keys,
            ->(channel : String) { config.channels.account_ids(channel) }
          ).find { |item| item.file == "#{id}.yaml" }
          reason = entry.try(&.status.reason) || "unknown"
          Result.new(409, nil, "workflow #{id} not loaded (#{reason}): 先启用或修复装载后再手动运行")
        end
      end
    end
  end
end
