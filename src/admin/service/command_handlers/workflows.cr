# workflows 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class RunsCancelHandler < CommandHandler
          def name : String
            "runs.cancel"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.runs_cancel(params)
          end
        end

        class RunsReplayHandler < CommandHandler
          def name : String
            "runs.replay"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.runs_replay(params)
          end
        end

        class WorkflowsCreateHandler < CommandHandler
          def name : String
            "workflows.create"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_write("workflows.create", params)
          end
        end

        class WorkflowsDeleteHandler < CommandHandler
          def name : String
            "workflows.delete"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_write("workflows.delete", params)
          end
        end

        class WorkflowsEnableHandler < CommandHandler
          def name : String
            "workflows.enable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_write("workflows.enable", params)
          end
        end

        class WorkflowsGetHandler < CommandHandler
          def name : String
            "workflows.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_get(params)
          end
        end

        class WorkflowsListHandler < CommandHandler
          def name : String
            "workflows.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_list
          end
        end

        class WorkflowsRunHandler < CommandHandler
          def name : String
            "workflows.run"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_run(params)
          end
        end

        class WorkflowsUpdateHandler < CommandHandler
          def name : String
            "workflows.update"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.workflows_write("workflows.update", params)
          end
        end
      end
    end
  end
end
