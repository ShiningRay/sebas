# workflows.run 手动立即运行的命令装配面（自 gateway_hooks.cr 拆出）。
#
# 与 GatewayFork 同形：本 module 由 GatewayDispatch 转递 include 进 Gateway，
# 方法直接访问宿主的 @store/@engine/@data_dir 实例变量——拆分只改代码组织，
# 不改行为（体量纪律：gateway_hooks.cr 物理行不得超 400）。

module Sebas
  module Platform
    module CLI
      module GatewayWorkflowRun
        # workflows.run 装配（手动立即运行）：Engine#start 单点启动，ctx_session
        # 由引擎按 workflow.agent 派生；账本复用配置面同一入口（与 runs.replay
        # 同型闭包）。
        private def wire_workflow_run : Nil
          ledger = Orchestration::Ledger.new(@store)
          @ipc.commands.workflow_run_writer = ::Sebas::Admin::Service::WorkflowRunWriter.new(
            @store, @engine, @data_dir,
            ->(task_id : String, event : String, payload : String) { ledger.append(task_id, event, payload) }
          )
        end
      end
    end
  end
end
