require "../command_handler"

# webhook 只读指标快照（M12.2-WP3 #1028）：IPC 与 HTTP /api/v1/metrics.hooks
# 同源经 Commands；GET、需管理面 token（非匿名）、无入参。
module Sebas
  module Admin
    module Service
      module CommandHandlers
        class MetricsHooksHandler < CommandHandler
          def name : String
            "metrics.hooks"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.metrics_hooks(params)
          end
        end
      end
    end
  end
end
