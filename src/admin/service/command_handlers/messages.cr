require "../command_handler"

# messages.send 管理命令 handler（M12.5-WP4 #1058）：IPC 与 HTTP 共用
# Commands#call；POST 路由由 registry 派生（/api/v1/messages.send），需 token
# （默认匿名=false，ANONYMOUS_READ 不变）。
module Sebas
  module Admin
    module Service
      module CommandHandlers
        class MessagesSendHandler < CommandHandler
          def name : String
            "messages.send"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.messages_send(params)
          end
        end
      end
    end
  end
end
