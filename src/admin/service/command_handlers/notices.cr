require "../command_handler"

# notices.broadcast / notices.list 管理命令 handler（M12.6-WP3 #1067）：
# IPC 与 HTTP 共用 Commands#call；POST/GET 路由由 registry 派生，二者均需 token
# （默认匿名=false，ANONYMOUS_READ 不变）。
module Sebas
  module Admin
    module Service
      module CommandHandlers
        class NoticesBroadcastHandler < CommandHandler
          def name : String
            "notices.broadcast"
          end

          def http_method : String
            "POST"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.notices_broadcast(params)
          end
        end

        class NoticesListHandler < CommandHandler
          def name : String
            "notices.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.notices_list(params)
          end
        end
      end
    end
  end
end
