# dingtalk 域命令 handler（M10.3-WP4 #890）：配对码生成/重发。CLI 与零构建
# 面板后端（HTTP 自动派生 /api/v1/dingtalk.pairing.regenerate）同源同一命令。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class DingtalkPairingRegenerateHandler < CommandHandler
          def name : String
            "dingtalk.pairing.regenerate"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.dingtalk_pairing_regenerate(params)
          end
        end
      end
    end
  end
end
