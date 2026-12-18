require "../../admin/commitment_admin"
require "../../admin/projection_admin"
require "../../orchestration/calendar/caldav_transport"
require "../../orchestration/calendar/multi_target_transport"
require "../../orchestration/calendar/projection_revoke"
require "./gateway_calendar"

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
        # 受控投影写端口（M7 #645）：启用且至少一个目标装配成功时非 nil。
        # 批次事务由调用方持 writer 发起（admin 命令面归后续包），故这里只暴露句柄。
        getter projection_writer : ::Sebas::Orchestration::Calendar::ProjectionWriter?

        # 装配结果：传输（可能 nil）与允许目标；别名避开多行 Tuple 字面量的解析歧义
        alias ProjectionWiring = Tuple(
          ::Sebas::Orchestration::Calendar::ProjectionTransport?,
          Array(::Sebas::Orchestration::Calendar::ProjectionTarget),
        )

        private def wire_admin_faces : Nil
          # 命令服务共用同一实例（M9.1-WP1 #677）：HTTP 与 IPC 走同一份语义实现。
          @http.commands = @ipc.commands
          commitment_admin = Admin::CommitmentAdmin.new(@store)
          @commitment_admin = commitment_admin
          @ipc.commitment_admin_handler = ->(command : String, params : JSON::Any) { commitment_admin.handle(command, params) }

          # 受控投影（#89）：写端口按 calendar.projection 装配；未配置或凭据缺失
          # 时撤销器为 nil → projections.revoke 503 fail-closed；projections.list 查真实库。
          transport, targets = build_projection_transport
          revoker = transport.try do |built|
            ::Sebas::Orchestration::Calendar::ProjectionRevoker.new(
              @store, built, enabled: true, allowed_targets: targets)
          end
          @projection_writer = transport.try do |built|
            ::Sebas::Orchestration::Calendar::ProjectionWriter.new(
              @store, built, enabled: true, allowed_targets: targets)
          end
          projection_admin = Admin::ProjectionAdmin.new(@store, revoker)
          @projection_admin = projection_admin
          @ipc.projection_admin_handler = ->(command : String, params : JSON::Any) { projection_admin.handle(command, params) }

          @http.commitment_admin = @commitment_admin
          @http.projection_admin = @projection_admin
          # 只读镜像同步驱动（契约 §9.13）：依赖上面建好的 commitment_admin 注入状态与唤醒闭包
          wire_calendar_mirror
        end

        # 按 calendar.projection 组装写传输（M7 #645）。
        #
        # 凭据只从 vault 读（配置文件里只有指针）：缺条目的目标记错误并跳过——
        # fail-closed 意味着「宁可不装配，也不发半可信的写请求」；全部目标失效时
        # 回落成 nil，admin 侧维持 503。CalDAV 传输构造不触网，故初始化阶段安全。
        private def build_projection_transport : ProjectionWiring
          projection = @config.calendar.projection
          return {nil, [] of ::Sebas::Orchestration::Calendar::ProjectionTarget} unless projection.enabled?

          transports = Hash(String, ::Sebas::Orchestration::Calendar::ProjectionTransport).new
          allowed = [] of ::Sebas::Orchestration::Calendar::ProjectionTarget
          projection.targets.each do |target|
            password = @vault.get("calendar", target.account, target.credential_name)
            if password.nil?
              Log.error do
                "calendar.projection: #{target.account}/#{target.collection} 缺少 vault 凭据 " \
                "#{target.credential_name}，跳过该目标"
              end
              next
            end
            username = target.username || @vault.get("calendar", target.account, "username")
            identity = ::Sebas::Orchestration::Calendar::ProjectionTarget.new(
              target.provider, target.account, target.collection)
            transports[identity.key] = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
              target.base_url, target.collection, username: username, password: password)
            allowed << identity
          end
          return {nil, allowed} if transports.empty?

          {::Sebas::Orchestration::Calendar::MultiTargetTransport.new(transports), allowed}
        end
      end
    end
  end
end
