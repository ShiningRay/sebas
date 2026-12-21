# accounts 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class AccountsCreateHandler < CommandHandler
          def name : String
            "accounts.create"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.create", params)
          end
        end

        class AccountsDeleteHandler < CommandHandler
          def name : String
            "accounts.delete"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.delete", params)
          end
        end

        class AccountsDisableHandler < CommandHandler
          def name : String
            "accounts.disable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.disable", params)
          end
        end

        class AccountsEnableHandler < CommandHandler
          def name : String
            "accounts.enable"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.enable", params)
          end
        end

        class AccountsGetHandler < CommandHandler
          def name : String
            "accounts.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_get(params)
          end
        end

        class AccountsListHandler < CommandHandler
          def name : String
            "accounts.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_list(params)
          end
        end

        class AccountsRotateCredentialHandler < CommandHandler
          def name : String
            "accounts.rotate-credential"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.rotate-credential", params)
          end
        end

        class AccountsStatusHandler < CommandHandler
          def name : String
            "accounts.status"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_status(params)
          end
        end

        class AccountsUpdateHandler < CommandHandler
          def name : String
            "accounts.update"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("accounts.update", params)
          end
        end

        class ChannelsProbeHandler < CommandHandler
          def name : String
            "channels.probe"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.accounts_dispatch("channels.probe", params)
          end
        end
      end
    end
  end
end
