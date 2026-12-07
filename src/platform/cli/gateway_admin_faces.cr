require "../../admin/commitment_admin"
require "../../admin/projection_admin"

# 管理面装配（M5.3-WP2 #74 承诺与提醒、M7.1-WP2 #89 受控投影）。
#
# 两处都是同一套「语义实现 + IPC handler + HTTP setter」三件套：放在一个方法
# 里，gateway.cr 只留一次调用，守住 #163 的 400 行约定（gateway_dispatch_spec）。
module Sebas
  module Platform
    module CLI
      class Gateway
        # 由 wire_admin_faces 在 initialize 内装配；nilable 供编译器确认「未装配」是合法态
        getter commitment_admin : Admin::CommitmentAdmin?
        getter projection_admin : Admin::ProjectionAdmin?

        private def wire_admin_faces : Nil
          commitment_admin = Admin::CommitmentAdmin.new(@store)
          @commitment_admin = commitment_admin
          @ipc.commitment_admin_handler = ->(command : String, params : JSON::Any) { commitment_admin.handle(command, params) }

          # 受控投影（#89）：写端口尚未接真 provider transport，撤销器注入 nil
          # → projections.revoke 503 fail-closed；projections.list 查真实库。
          projection_admin = Admin::ProjectionAdmin.new(@store)
          @projection_admin = projection_admin
          @ipc.projection_admin_handler = ->(command : String, params : JSON::Any) { projection_admin.handle(command, params) }

          @http.commitment_admin = @commitment_admin
          @http.projection_admin = @projection_admin
        end
      end
    end
  end
end
