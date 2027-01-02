require "json"
require "./codes"
require "./state_store"
require "./supervisor_contract"

module Sebas
  module Platform
    module Update
      # 监督器启动决策与 pending 阶段推进（self-update.md §7–§8，M13-WP3 #1143）。
      # 所有状态转换都在 `updates/lock` 内原子读-改-写；任一失败原样抛出 UpdateError。
      module SupervisorState
        extend self

        # 一次启动决策：version=nil 且 stop=true 表示 blocked_schema_incompatible 停机告警。
        record StartPlan, version : String?, target : Bool = false, stop : Bool = false, alert : String? = nil

        def with_lock(root : Path, host : String, &)
          StateStore.acquire_lock(root, host)
          begin
            yield
          ensure
            StateStore.release_lock(root, host)
          end
        end

        private def now_iso : String
          Time.utc.to_rfc3339
        end

        private def pending_with(pending : StateStore::PendingState, *, phase : String? = nil,
                                 attempts : Int32? = nil, error : String? = pending.error) : StateStore::PendingState
          StateStore::PendingState.new(
            pending.schema_version, pending.attempt_id, pending.target_version,
            pending.target_platform, pending.manifest_sha256, pending.asset_sha256,
            pending.db_target_schema, pending.db_rollback_ok_to,
            phase || pending.phase, attempts || pending.attempts, pending.max_attempts,
            error, now_iso)
        end

        private def require_current(root : Path) : StateStore::CurrentState
          StateStore.read_current(root) ||
            raise UpdateError.new(RejectionCode::STATE_CORRUPT,
              "updates/current.json missing; supervisor refuses to start")
        end

        # 监督器启动（或每次子进程结束后的下一轮）版本决策：
        # - 无 pending / failed / rolled_back → 启动 current.version；
        # - blocked_schema_incompatible → 停机告警（stop=true，不启动任何版本）；
        # - staged / draining → 置 restarting、attempts+1，启动目标版本（无需排空）；
        # - restarting / verifying（崩溃恢复）→ current 已是目标版本即补完清理；否则
        #   未超限重试目标版本，超限走耗尽分类；
        # - current 缺失/损坏 → fail-closed（state_corrupt）。
        def plan_start(root : Path, host : String) : StartPlan
          with_lock(root, host) do
            current = require_current(root)
            pending = StateStore.read_pending(root)
            return StartPlan.new(current.version) unless pending
            case pending.phase
            when "blocked_schema_incompatible"
              StartPlan.new(nil, stop: true,
                alert: "update blocked: schema incompatible (target #{pending.target_version})")
            when "failed", "rolled_back"
              StartPlan.new(current.version)
            when "staged", "draining"
              start_target_locked(root, current, pending)
            when "restarting", "verifying"
              if current.version == pending.target_version
                StateStore.clear_pending(root) # 提交 current 后崩溃：补完 active 清理
                StartPlan.new(current.version)
              else
                retry_or_exhausted_locked(root, current, pending)
              end
            else
              raise UpdateError.new(RejectionCode::STATE_CORRUPT,
                "unexpected pending phase #{pending.phase.inspect}")
            end
          end
        end

        private def start_target_locked(root : Path, current : StateStore::CurrentState,
                                        pending : StateStore::PendingState) : StartPlan
          return exhausted_locked(root, current, pending) if pending.attempts >= pending.max_attempts
          StateStore.write_pending(root, pending_with(pending, phase: "restarting",
            attempts: pending.attempts + 1, error: nil))
          StartPlan.new(pending.target_version, target: true)
        end

        private def retry_or_exhausted_locked(root : Path, current : StateStore::CurrentState,
                                              pending : StateStore::PendingState) : StartPlan
          if pending.attempts < pending.max_attempts
            StateStore.write_pending(root, pending_with(pending, attempts: pending.attempts + 1))
            return StartPlan.new(pending.target_version, target: true)
          end
          exhausted_locked(root, current, pending)
        end

        # 尝试次数耗尽（§8）：未触碰数据（restarting）→ failed 回旧版；已进入 verifying →
        # 仅当 db_rollback_ok_to 含旧 current 的 schema 版本才自动回退（rolled_back），
        # 否则 blocked_schema_incompatible 停机告警。
        private def exhausted_locked(root : Path, current : StateStore::CurrentState,
                                     pending : StateStore::PendingState) : StartPlan
          case pending.phase
          when "verifying"
            if pending.db_rollback_ok_to.includes?(current.db_target_schema)
              StateStore.write_pending(root, pending_with(pending, phase: "rolled_back",
                error: "update failed after touching data; rolled back to #{current.version}"))
              StartPlan.new(current.version)
            else
              StateStore.write_pending(root, pending_with(pending, phase: "blocked_schema_incompatible",
                error: "update failed after touching data; rollback to #{current.version} is not declared safe"))
              StartPlan.new(nil, stop: true,
                alert: "update blocked: schema incompatible (target #{pending.target_version})")
            end
          else
            StateStore.write_pending(root, pending_with(pending, phase: "failed",
              error: "update attempt exhausted at phase #{pending.phase}"))
            StartPlan.new(current.version)
          end
        end

        # 子进程退出码 75（§7.2）：仅当 pending 为 staged/draining 才切版本；否则返回 nil，
        # 调用方原样上报退出码。切版本 = 原子置 restarting、attempts+1 并返回目标启动计划。
        def accept_exit_restart(root : Path, host : String) : StartPlan?
          with_lock(root, host) do
            pending = StateStore.read_pending(root)
            return unless pending
            return unless pending.phase == "staged" || pending.phase == "draining"
            current = require_current(root)
            if pending.attempts >= pending.max_attempts
              return exhausted_locked(root, current, pending)
            end
            StateStore.write_pending(root, pending_with(pending, phase: "restarting",
              attempts: pending.attempts + 1, error: nil))
            StartPlan.new(pending.target_version, target: true)
          end
        end

        # 目标版本尝试失败（子进程非 0/非 75 退出或启动失败）：restarting/verifying 内
        # 未超限重试，超限走耗尽分类；非目标尝试返回 nil。
        def record_attempt_failure(root : Path, host : String, message : String) : StartPlan?
          with_lock(root, host) do
            current = require_current(root)
            pending = StateStore.read_pending(root)
            return unless pending
            return unless pending.phase == "restarting" || pending.phase == "verifying"
            if pending.attempts < pending.max_attempts
              StateStore.write_pending(root, pending_with(pending,
                attempts: pending.attempts + 1, error: message))
              return StartPlan.new(pending.target_version, target: true)
            end
            exhausted_locked(root, current, pending_with(pending, error: message))
          end
        end

        # 目标版本 gateway 打开数据库并完成迁移成功后置 phase=verifying（§7.3）。
        def mark_verifying(root : Path, host : String) : Nil
          with_lock(root, host) do
            pending = StateStore.read_pending(root)
            return unless pending
            return if pending.phase == "verifying"
            return unless {"restarting", "staged", "draining"}.includes?(pending.phase)
            StateStore.write_pending(root, pending_with(pending, phase: "verifying"))
          end
        end

        # 排空请求受理（§7.2）：存在合法 staged pending 即置 draining 并返回该记录；
        # 无 pending 或非 staged（如已 draining/failed）返回 nil。
        def mark_draining(root : Path, host : String) : StateStore::PendingState?
          with_lock(root, host) do
            pending = StateStore.read_pending(root)
            return unless pending
            return unless pending.phase == "staged"
            updated = pending_with(pending, phase: "draining")
            StateStore.write_pending(root, updated)
            updated
          end
        end

        # ready 全过：原子写 current.json 并删除 pending.json（§7.3）。
        def commit_active(root : Path, host : String, target_version : String) : Nil
          with_lock(root, host) do
            pending = StateStore.read_pending(root)
            return unless pending
            return unless pending.target_version == target_version
            current = require_current(root)
            StateStore.write_current(root, StateStore::CurrentState.new(
              StateStore::STATE_SCHEMA_VERSION, current.install_id, pending.target_version,
              pending.target_platform, pending.asset_sha256, pending.db_target_schema,
              now_iso))
            StateStore.clear_pending(root)
          end
        end
      end
    end
  end
end
