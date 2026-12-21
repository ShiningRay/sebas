# providers_models 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class ModelsAddHandler < CommandHandler
          def name : String
            "models.add"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.models_write("models.add", params)
          end
        end

        class ModelsEnableHandler < CommandHandler
          def name : String
            "models.enable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.models_write("models.enable", params)
          end
        end

        class ModelsListHandler < CommandHandler
          def name : String
            "models.list"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.models_list(params)
          end
        end

        class ModelsRefreshHandler < CommandHandler
          def name : String
            "models.refresh"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.models_refresh(params)
          end
        end

        class ModelsRemoveHandler < CommandHandler
          def name : String
            "models.remove"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.models_write("models.remove", params)
          end
        end

        class ProvidersCreateHandler < CommandHandler
          def name : String
            "providers.create"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_write("providers.create", params)
          end
        end

        class ProvidersDeleteHandler < CommandHandler
          def name : String
            "providers.delete"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_write("providers.delete", params)
          end
        end

        class ProvidersGetHandler < CommandHandler
          def name : String
            "providers.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_get(params)
          end
        end

        class ProvidersListHandler < CommandHandler
          def name : String
            "providers.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_list(params)
          end
        end

        class ProvidersRotateKeyHandler < CommandHandler
          def name : String
            "providers.rotate-key"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_rotate(params)
          end
        end

        class ProvidersUpdateHandler < CommandHandler
          def name : String
            "providers.update"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.providers_write("providers.update", params)
          end
        end
      end
    end
  end
end
