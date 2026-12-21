# recoveries 域命令 handler（M10.1-WP2 #1021）：元数据单源 + 过渡期
# legacy 委托（call → Commands#call_legacy）。WP3/WP4 逐域把委托换成
# 真实现——换的只是 call 体，name/http_method 元数据不动。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class RecoveriesCancelHandler < CommandHandler
          def name : String
            "recoveries.cancel"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.recoveries_write("cancel", params)
          end
        end

        class RecoveriesResumeHandler < CommandHandler
          def name : String
            "recoveries.resume"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.recoveries_write("resume", params)
          end
        end

        class RecoveriesRetryHandler < CommandHandler
          def name : String
            "recoveries.retry"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.recoveries_write("retry", params)
          end
        end

        class RecoveriesSkipHandler < CommandHandler
          def name : String
            "recoveries.skip"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.recoveries_write("skip", params)
          end
        end
      end
    end
  end
end
