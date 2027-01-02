require "json"
require "db"
require "socket"
require "../../version"
require "../../platform/update/supervisor_contract"
require "../../platform/update/supervisor_state"
require "../../platform/update/state_store"
require "../../admin/tui/client"
require "../../admin/ipc/protocol"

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

        # 受管根（CLI 在 Gateway 构造后注入；nil = 非受管安装）。
        def managed_root=(root : Path?) : Nil
          @managed_root = root
        end

        # 装配：认证 IPC 排空命令处理器 + 启动期 ready 前置（受管根注入后调用；须早于 run）。
        def wire_update_gate! : Nil
          @ipc.update_drain_handler = ->(frame : ::Sebas::Admin::IPC::Frame) { handle_update_drain(frame) }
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

        # 监听后 ready 校验与提交（Gateway#run 在 ipc/http listen 之后调用）。
        def update_ready_complete! : Nil
          return unless @update_ready_active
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
          @admission_open.set(false)
          @triggers.stop
          @scheduling.shutdown
          drained = wait_for_update_drain(update_drain_timeout)
          Log.info { "update drain finished (drained=#{drained})" }
          schedule_update_exit
          payload = Hash(String, JSON::Any){
            "status"         => JSON::Any.new("draining"),
            "drained"        => JSON::Any.new(drained),
            "target_version" => JSON::Any.new(pending.target_version),
          }
          ::Sebas::Admin::IPC.ok(id, payload)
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
