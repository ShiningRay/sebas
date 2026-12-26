# agents 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class AgentsCreateHandler < CommandHandler
          def name : String
            "agents.create"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.agents_create(params)
          end
        end

        class AgentsListHandler < CommandHandler
          def name : String
            "agents.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.agents_list
          end
        end

        class AgentsGetHandler < CommandHandler
          def name : String
            "agents.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.agents_get(params)
          end
        end

        class AgentsImportHandler < CommandHandler
          def name : String
            "agents.import"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.agents_import(params)
          end
        end

        class AgentsUpdateHandler < CommandHandler
          def name : String
            "agents.update"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.agents_update(params)
          end
        end
      end
    end
  end
end
