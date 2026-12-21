# tools_skills 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class SkillsListHandler < CommandHandler
          def name : String
            "skills.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.call_legacy(name, params)
          end
        end

        class SkillsViewHandler < CommandHandler
          def name : String
            "skills.view"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.call_legacy(name, params)
          end
        end

        class ToolsListHandler < CommandHandler
          def name : String
            "tools.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.call_legacy(name, params)
          end
        end
      end
    end
  end
end
