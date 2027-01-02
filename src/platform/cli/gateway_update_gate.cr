require "json"
require "db"
require "socket"
require "../../version"
require "../../platform/update/supervisor_contract"
require "../../platform/update/supervisor_state"
require "../../platform/update/state_store"
require "../../platform/update/auto_updater"
require "../../platform/update/checker"
require "../../platform/update/stager"
require "../../admin/tui/client"
require "../../admin/ipc/protocol"
require "../../admin/service/update_view"

module Sebas
  module Platform
    module CLI
      # 更新协议的 Gateway 侧闸门（self-update.md §7.2–§7.3，M13-WP3 #1143）：
      # - 启动 ready 闸：本进程是 pending 目标版本时，关闭准入闸 → 置 phase=verifying →
      #   监听 IPC/HTTP 后做 ready 校验（DB 打开与迁移、IPC 响应版本一致、HTTP 监听就绪）→
      #   全过才原子写 current.json、清 pending.json 并开闸；任一失败抛 UpdateError 非零退出。
      # - 排空控制（认证 IPC `update.drain_for_update`）：仅受监督实例（SEBAS_SUPERVISED=1）
      #   且存在 staged pending 时受理 → 置 draining → 关准入闸、停触发扫描与调度派发 →
      #   有界等待在途 turn/run（update.drain_timeout_seconds）→ 交回退出接线（退出码 75）。
      module GatewayUpdateGate
        Log                   = Sebas::Log.for("gateway.update")
        TERMINAL_RUN_STATUSES = ["done", "failed", "stopped", "cancelled", "interrupted"]

        # 宿主 Gateway 上的状态（Crystal 模块可声明实例变量，见 GatewayTurn 先例）。
        @managed_root : Path? = nil
        @admission_open = Atomic(Bool).new(true)
        @update_ready_active = false
        @update_inflight = Atomic(Int32).new(0)
        property update_exit_handler : Proc(Int32, Nil)? = nil
        property update_updater : ::Sebas::Platform::Update::AutoUpdater? = nil

        # 受管根（CLI 在 Gateway 构造后注入；nil = 非受管安装）。
        def managed_root=(root : Path?) : Nil
          @managed_root = root
        end

        # 装配：认证 IPC 排空命令处理器 + update.status 只读视图 + 自动检查执行器 +
        # 启动期 ready 前置（受管根注入后调用；须早于 run）。
        def wire_update_gate! : Nil
          @ipc.update_drain_handler = ->(frame : ::Sebas::Admin::IPC::Frame) { handle_update_drain(frame) }
          @ipc.commands.update_view = ::Sebas::Admin::Service::UpdateView.new(-> { @managed_root })
          if root = @managed_root
            if cfg = @config.update
              @update_updater = ::Sebas::Platform::Update::AutoUpdater.new(
                root, cfg, ::Sebas::Platform::Update::Checker.new,
                -> { update_idle? },
                ->(major : Bool, pre : Bool) { auto_apply_update(major, pre); nil })
            end
          end
          update_ready_prepare!
        end

        # 准入闸（ready 与排空共用）：true=接收入站；受管目标启动与排空中为 false。
        def admission_open? : Bool
          @admission_open.get
        end

        # 受管目标启动前置（Gateway#run 开头调用）：返回是否进入 ready 协议。
        def update_ready_prepare! : Nil
          root = @managed_root
          return unless root
          pending = Update::StateStore.read_pending(root)
          return unless pending
          return unless pending.target_version == ::Sebas::VERSION
          return unless {"restarting", "verifying", "staged", "draining"}.includes?(pending.phase)
          @admission_open.set(false)
          @update_ready_active = true
          # 数据库打开与迁移已在 Gateway 构造期 Store.new 完成；此刻起数据可能被触碰
          Update::SupervisorState.mark_verifying(root, update_state_host)
        end

        # 监听后 ready 校验与提交（Gateway#run 在 ipc/http listen 之后调用）；随后启动
        # 自动检查 fiber（受管 + update 配置存在 + auto_check 开）。
        def update_ready_complete! : Nil
          complete_ready_gate! if @update_ready_active
          start_update_auto_checker
        end

        private def complete_ready_gate! : Nil
          root = @managed_root || raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
            "managed root unavailable during ready check")
          pending = Update::StateStore.read_pending(root) ||
                    raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                      "pending.json missing during ready check")
          unless pending.target_version == ::Sebas::VERSION
            raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
              "running version #{::Sebas::VERSION} does not match pending target #{pending.target_version}")
          end
          check_db_ready!(pending)
          check_ipc_ready!
          check_http_ready!
          Update::SupervisorState.commit_active(root, update_state_host, pending.target_version)
          @update_ready_active = false
          @admission_open.set(true)
          Log.info { "update ready: activated #{pending.target_version}" }
        end

        # 认证 IPC 控制命令 update.drain_for_update 的处理（IPC server 已做认证）。
        def handle_update_drain(frame : ::Sebas::Admin::IPC::Frame) : String
          id = frame.id
          unless Update::SupervisorContract.supervised?
            return ::Sebas::Admin::IPC.error(id,
              "not_supervised: gateway is not running under sebas supervisor",
              code: Update::SupervisorCode::NOT_SUPERVISED)
          end
          root = @managed_root
          unless root
            return ::Sebas::Admin::IPC.error(id,
              "state_corrupt: managed root is unavailable",
              code: Update::RejectionCode::STATE_CORRUPT)
          end
          pending = Update::SupervisorState.mark_draining(root, update_state_host)
          unless pending
            return ::Sebas::Admin::IPC.error(id,
              "no_staged_update: no staged pending update to drain for",
              code: Update::SupervisorCode::NO_STAGED_UPDATE)
          end
          drained = perform_update_drain
          payload = Hash(String, JSON::Any){
            "status"         => JSON::Any.new("draining"),
            "drained"        => JSON::Any.new(drained),
            "target_version" => JSON::Any.new(pending.target_version),
          }
          ::Sebas::Admin::IPC.ok(id, payload)
        end

        # 排空公共路径（IPC 排空命令与自动应用共用）：关准入闸、停触发扫描与调度派发、
        # 有界等待在途 turn/run，随后交回退出接线（退出码 75）。
        private def perform_update_drain : Bool
          @admission_open.set(false)
          @triggers.stop
          @scheduling.shutdown
          drained = wait_for_update_drain(update_drain_timeout)
          Log.info { "update drain finished (drained=#{drained})" }
          schedule_update_exit
          drained
        end

        # 自动检查 fiber（§9）：按 check_interval_minutes 定时跑；auto_check 默认开。
        private def start_update_auto_checker : Nil
          updater = @update_updater
          cfg = @config.update
          return unless updater && cfg
          return unless cfg.auto_check?
          interval = cfg.check_interval_minutes.minutes
          spawn(name: "sebas-update-auto-check") do
            loop do
              sleep interval
              break if @stopping_scan.get
              updater.check_once
            end
          end
        end

        # 自动应用（§9）：复用 WP2 Stager 暂存 + WP3 排空路径；非受监督实例只暂存不排空
        # （下次监督器启动生效）。
        private def auto_apply_update(allow_major : Bool, allow_prerelease : Bool) : Nil
          root = @managed_root || return
          cfg = @config.update || return
          stager = ::Sebas::Platform::Update::Stager.new(root: root, channel: cfg.channel)
          outcome = stager.apply(allow_major: allow_major, allow_prerelease: allow_prerelease)
          return unless outcome.kind == :applied
          return unless ::Sebas::Platform::Update::SupervisorContract.supervised?
          # 暂存耗时窗口内可能已来新工作：排空前重新核空闲，忙则保持 staged 不排空
          # （下次监督器启动或手动 apply 生效；不打断在途工作）。
          unless update_idle?
            Log.info { "auto update staged but gateway became busy; leaving pending staged" }
            return
          end
          return unless ::Sebas::Platform::Update::SupervisorState.mark_draining(root, update_state_host)
          perform_update_drain
        rescue ex : ::Sebas::Platform::Update::UpdateError
          Log.warn { "auto update apply failed: #{ex.message}" }
        rescue ex
          Log.warn(exception: ex) { "auto update apply failed" }
        end

        # 空闲判定（§9 自动应用闸）：无在途 turn/run，且无 collecting/sealed/queued 批；
        # 探针异常保守视为忙。
        def update_idle? : Bool
          return false if update_inflight_count > 0
          return false unless @store.collecting_batches.empty?
          return false unless @store.recoverable_batches.empty?
          true
        rescue ex
          Log.warn(exception: ex) { "idle probe failed; treating as busy" }
          false
        end

        # 在途 turn/run 数：agent_turn 计数（@update_inflight）+ 非终态 run。
        def update_inflight_count : Int32
          @update_inflight.get + update_active_runs
        end

        def update_turn_started : Nil
          @update_inflight.add(1)
        end

        def update_turn_finished : Nil
          @update_inflight.sub(1)
        end

        private def update_state_host : String
          System.hostname
        end

        private def update_drain_timeout : Time::Span
          (@config.update.try(&.drain_timeout_seconds) || 120).seconds
        end

        private def wait_for_update_drain(timeout : Time::Span) : Bool
          deadline = Time.instant + timeout
          loop do
            return true if update_inflight_count <= 0
            return false if Time.instant >= deadline
            sleep 25.milliseconds
          end
        end

        # 探针失败不判「无在途」：保守返回 1 让排空等到超时再收口，绝不在读不到状态时报 drained=true。
        private def update_active_runs : Int32
          @store.runs_with_payload(nil).count { |row| !TERMINAL_RUN_STATUSES.includes?(row.status) }.to_i32
        rescue ex
          Log.warn(exception: ex) { "drain active-run probe failed; treating as in-flight" }
          1
        end

        # 退出接线：响应帧先返回，再由注入的 update_exit_handler 走 shutdown → 退出 75。
        private def schedule_update_exit : Nil
          handler = @update_exit_handler
          return unless handler
          spawn(name: "sebas-update-exit") do
            sleep 30.milliseconds
            handler.call(Update::SupervisorContract::EXIT_RESTART)
          end
        end

        private def check_db_ready!(pending : Update::StateStore::PendingState) : Nil
          uri = "sqlite3:#{(@data_dir / "sebas.db").to_s.gsub('\\', '/')}?initial_pool_size=1&max_pool_size=1"
          version = ::DB.open(uri) do |db|
            db.scalar("PRAGMA user_version").as(Int64).to_i32
          end
          if version <= 0
            raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT, "db schema version is 0")
          end
          if pending.db_target_schema > 0 && version != pending.db_target_schema
            raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
              "db schema v#{version} does not match target_schema #{pending.db_target_schema}")
          end
        rescue ex : Update::UpdateError
          raise ex
        rescue ex
          raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
            "db ready check failed: #{ex.class.name}")
        end

        private def check_ipc_ready! : Nil
          client = ::Sebas::Admin::TUI::Client.new(@ipc.discovery_path,
            read_timeout: 5.seconds, connect_timeout: 5.seconds)
          begin
            unless client.handshake
              raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                "IPC ready check: handshake failed")
            end
            response = client.request("system.health", {} of String => JSON::Any, "update-ready")
            unless response && response["ok"]?.try(&.as_bool?)
              raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                "IPC ready check: system.health failed")
            end
            reported = response["payload"]?.try(&.["version"]?).try(&.as_s?)
            unless reported == ::Sebas.version_string
              raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                "IPC ready check: version mismatch (#{reported.inspect})")
            end
          ensure
            client.close
          end
        rescue ex : Update::UpdateError
          raise ex
        rescue ex
          raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
            "IPC ready check failed: #{ex.class.name}")
        end

        private def check_http_ready! : Nil
          host = case @http.bind
                 when "0.0.0.0" then "127.0.0.1"
                 when "::"      then "::1"
                 else                @http.bind
                 end
          sock = ::TCPSocket.new(host, @http.port, connect_timeout: 5.seconds)
          sock.close
        rescue ex
          raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
            "HTTP ready check failed: #{ex.class.name}")
        end
      end
    end
  end
end
