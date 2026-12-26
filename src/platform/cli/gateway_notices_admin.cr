require "../../admin/service/notices"

# notices 管理面装配（M12.6-WP3 #1067）：把 NoticesService 注入共享 Commands；
# 目标快照/limits 通过闭包读当前 @config（热更新换引用后下一次发射生效），
# admission 回调复用 GatewayNotices#admit_notice（与 WP2 同一条链路）。
module Sebas
  module Platform
    module CLI
      module GatewayNoticesAdmin
        private def wire_notices_admin : Nil
          @ipc.commands.notices_service = ::Sebas::Admin::Service::NoticesService.new(
            @store,
            -> { @config.agents.keys },
            -> { @config.notices },
            ->(delivery : ::Sebas::Orchestration::Notices::Delivery) { admit_notice(delivery) }
          )
        end
      end
    end
  end
end
