# bindings 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class BindingsCreateHandler < CommandHandler
          def name : String
            "bindings.create"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.bindings_write("bindings.create", params)
          end
        end

        class BindingsListHandler < CommandHandler
          def name : String
            "bindings.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.bindings_list
          end
        end

        class BindingsRemoveHandler < CommandHandler
          def name : String
            "bindings.remove"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.bindings_write("bindings.remove", params)
          end
        end
      end
    end
  end
end
