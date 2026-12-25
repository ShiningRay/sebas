require "../command_handler"

# email 丢弃只读列表（M12.3-WP3 #1040）：IPC 与 HTTP /api/v1/inbound.drops.list
# 同源经 Commands；GET、需管理 token（非匿名），只返回元数据。
module Sebas
  module Admin
    module Service
      module CommandHandlers
        class InboundDropsListHandler < CommandHandler
          def name : String
            "inbound.drops.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.inbound_drops_list(params)
          end
        end
      end
    end
  end
end
