# plugins 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class PluginsActivateHandler < CommandHandler
          def name : String
            "plugins.activate"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.activate", params)
          end
        end

        class PluginsDisableHandler < CommandHandler
          def name : String
            "plugins.disable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.disable", params)
          end
        end

        class PluginsEnableHandler < CommandHandler
          def name : String
            "plugins.enable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.enable", params)
          end
        end

        class PluginsGetHandler < CommandHandler
          def name : String
            "plugins.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_get(params)
          end
        end

        class PluginsInstallHandler < CommandHandler
          def name : String
            "plugins.install"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.install", params)
          end
        end

        class PluginsListHandler < CommandHandler
          def name : String
            "plugins.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_list(params)
          end
        end

        class PluginsRollbackHandler < CommandHandler
          def name : String
            "plugins.rollback"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.rollback", params)
          end
        end

        class PluginsUninstallHandler < CommandHandler
          def name : String
            "plugins.uninstall"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_write("plugins.uninstall", params)
          end
        end

        class PluginsValidateHandler < CommandHandler
          def name : String
            "plugins.validate"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.plugins_validate(params)
          end
        end
      end
    end
  end
end
