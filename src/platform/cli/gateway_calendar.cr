require "./calendar_connector_factory"
require "../../orchestration/calendar/sync_runner"

# 只读镜像同步驱动的 gateway 装配（calendar.connectors，契约 §9.13）。
#
# 本 module 由 Gateway 直接重开类，方法访问宿主实例变量（同 gateway_admin_faces.cr）。
# 生命周期：
# - wire：initialize 内按当前配置装配；循环不在这里起——构造期零网络 I/O；
# - start：run 里恢复完成后起循环（先跑第一轮再按间隔轮询）；
# - reapply：热更新末尾比较连接器签名，变了才停旧起新（签名不含秘密）；
# - stop：shutdown 停循环，在途的一轮跑完即退。
# 管理面（external.collections.list / external.sync.trigger）经闭包在调用时取当前驱动，
# 热换后不需要重新注入。
module Sebas
  module Platform
    module CLI
      class Gateway
        getter calendar_sync : ::Sebas::Orchestration::Calendar::SyncRunner?
        @calendar_sync_signature : String? = nil
        @calendar_sync_started = Atomic(Bool).new(false)

        private def wire_calendar_mirror : Nil
          rebuild_calendar_sync(@config)
          admin = @commitment_admin
          return unless admin
          admin.mirror_status_provider = -> do
            @calendar_sync.try(&.status_json) || [] of JSON::Any
          end
          admin.mirror_sync_trigger = -> { @calendar_sync.try(&.wake) || false }
        end

        # 按连接器签名重建驱动；返回「重建前旧驱动是否在跑」。签名未变则原样保留，不打断在途一轮。
        private def rebuild_calendar_sync(config : Config::Config) : Bool
          signature = config.calendar.connectors_signature
          return false if signature == @calendar_sync_signature && @calendar_sync
          was_running = @calendar_sync.try(&.running?) || false
          @calendar_sync.try(&.stop)
          outcome = CalendarConnectorFactory.build(config.calendar, @vault)
          outcome.issues.each do |issue|
            Log.warn do
              "calendar connector not assembled: #{issue.provider}/#{issue.account} #{issue.code}: #{issue.message}"
            end
          end
          @calendar_sync = ::Sebas::Orchestration::Calendar::SyncRunner.new(
            @store, outcome.connectors, outcome.issues, config.calendar.sync.interval)
          @calendar_sync_signature = signature
          was_running
        end

        # 热更新重应用：放在 apply_config 末尾（@config 已换新），失败路径不经过这里。
        # 旧驱动在跑、或网关已过启动点（当时可能还没有连接器），新驱动都要接着跑。
        private def reapply_calendar_sync(config : Config::Config) : Nil
          was_running = rebuild_calendar_sync(config)
          @calendar_sync.try(&.start) if was_running || @calendar_sync_started.get
        end

        private def start_calendar_sync : Nil
          @calendar_sync_started.set(true)
          @calendar_sync.try(&.start)
        end

        private def stop_calendar_sync : Nil
          @calendar_sync_started.set(false)
          @calendar_sync.try(&.stop)
        end
      end
    end
  end
end
