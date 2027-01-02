require "json"
require "file_utils"
require "./codes"

module Sebas
  module Platform
    module Update
      # updates/ 状态文件的唯一读写模型（self-update.md §5.2/§5.3，E6 静态部分）：
      # current / pending / launch 三个 JSON 闭集类型 + 同目录临时文件原子替换 +
      # updates/lock 单实例互斥。后续包（获取/监督/CLI）只消费本模块原语。
      module StateStore
        extend self

        STATE_SCHEMA_VERSION = 1

        # pending.phase 闭集（§5.1）：`active` 以清理 pending.json 表示，不在集合内。
        PENDING_PHASES = ["staged", "draining", "restarting", "verifying",
                          "failed", "rolled_back", "blocked_schema_incompatible"]
        DEFAULT_MAX_ATTEMPTS = 2

        class CurrentState
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter schema_version : Int32
          getter install_id : String
          getter version : String
          getter platform : String
          getter asset_sha256 : String
          getter db_target_schema : Int32
          getter confirmed_at : String

          def initialize(@schema_version, @install_id, @version, @platform,
                         @asset_sha256, @db_target_schema, @confirmed_at)
          end
        end

        class PendingState
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter schema_version : Int32
          getter attempt_id : String
          getter target_version : String
          getter target_platform : String
          getter manifest_sha256 : String
          getter asset_sha256 : String
          getter db_target_schema : Int32
          getter db_rollback_ok_to : Array(Int32)
          getter phase : String
          getter attempts : Int32
          getter max_attempts : Int32
          getter error : String?
          getter updated_at : String

          def initialize(@schema_version, @attempt_id, @target_version, @target_platform,
                         @manifest_sha256, @asset_sha256, @db_target_schema,
                         @db_rollback_ok_to, @phase, @attempts, @max_attempts,
                         @error, @updated_at)
          end
        end

        class LaunchState
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter schema_version : Int32
          getter cwd : String
          getter args : Array(String)

          def initialize(@schema_version, @cwd, @args)
          end
        end

        # 上次检查结果投影（self-update.md §9，M13-WP4 #1144）：仅自动检查 fiber 写入，
        # 供 `update status` / `update.status` 只读展示；CLI check 不落盘。
        class LastCheck
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter schema_version : Int32
          getter checked_at : String
          getter current_version : String
          getter latest_version : String
          getter channel : String
          getter? available : Bool

          def initialize(@schema_version, @checked_at, @current_version, @latest_version,
                         @channel, @available)
          end
        end

        class LockRecord
          include JSON::Serializable
          include JSON::Serializable::Strict

          getter host : String
          getter pid : Int32
          getter created_at : String

          def initialize(@host, @pid, @created_at)
          end
        end

        # ---- 读 ----

        # 缺省文件 = 状态不存在（nil）；存在但非法 JSON / 未知键 / 缺字段一律
        # state_corrupt fail-closed，不猜测恢复（§5.3）。phase 值不在闭集同样 corrupt。
        def read_current(root : Path) : CurrentState?
          path = root / "updates" / "current.json"
          return unless File.file?(path)
          state = parse_strict(CurrentState, path, File.read(path))
          state
        end

        def read_pending(root : Path) : PendingState?
          path = root / "updates" / "pending.json"
          return unless File.file?(path)
          state = parse_strict(PendingState, path, File.read(path))
          unless PENDING_PHASES.includes?(state.phase)
            raise UpdateError.new(RejectionCode::STATE_CORRUPT,
              "pending.json phase #{state.phase.inspect} is outside the closed set")
          end
          state
        end

        def read_launch(root : Path) : LaunchState?
          path = root / "updates" / "launch.json"
          return unless File.file?(path)
          parse_strict(LaunchState, path, File.read(path))
        end

        def read_last_check(root : Path) : LastCheck?
          path = root / "updates" / "last_check.json"
          return unless File.file?(path)
          parse_strict(LastCheck, path, File.read(path))
        end

        # ---- 原子写（§5.3）----

        # 同目录临时文件 → 写入 → flush → fsync → 原子 rename。读者要么看到
        # 旧完整文件要么看到新完整文件。写失败清理临时文件后上抛，原文件不动。
        def write_atomic(path : Path, content : String) : Nil
          dir = path.parent
          temp = dir / ".#{path.basename}.tmp-#{Random::Secure.hex(6)}"
          begin
            File.open(temp, "w") do |io|
              io.write(content.to_slice)
              io.flush
              io.fsync
            end
            File.rename(temp, path)
          rescue ex
            File.delete(temp) if File.exists?(temp)
            raise UpdateError.new(RejectionCode::STATE_CORRUPT,
              "atomic state write failed for #{path}: #{ex.message}")
          end
        end

        def write_current(root : Path, state : CurrentState) : Nil
          write_atomic(root / "updates" / "current.json", state.to_json)
        end

        def write_pending(root : Path, state : PendingState) : Nil
          write_atomic(root / "updates" / "pending.json", state.to_json)
        end

        def write_launch(root : Path, state : LaunchState) : Nil
          write_atomic(root / "updates" / "launch.json", state.to_json)
        end

        def write_last_check(root : Path, state : LastCheck) : Nil
          write_atomic(root / "updates" / "last_check.json", state.to_json)
        end

        # 清 pending = `active`（§5.1）；清空目标文件（不存在视为已清）。
        def clear_pending(root : Path) : Nil
          path = root / "updates" / "pending.json"
          File.delete(path) if File.file?(path)
        end

        # ---- 单实例互斥（§5.3）----

        # 锁 = 目录 updates/lock/ + 内部 owner.json（属主记录）。独占创建用
        # mkdir 的原子性（Crystal 文件模式不支持 O_EXCL 的 "x"；mkdir 三平台
        # 原子且语义等同「存在即失败」）。崩溃遗留锁仅在同主机且属主 pid 已
        # 不存活时回收；异机锁无法核实存活，不回收——报告持锁属主交人工
        # （跨机失联口径）。
        def acquire_lock(root : Path, host : String, pid : Int32 = Process.pid.to_i32,
                         now : String = Time.utc.to_rfc3339) : Nil
          dir = root / "updates" / "lock"
          record = LockRecord.new(host, pid, now)
          if Dir.exists?(dir)
            holder = read_lock(root)
            unless holder
              raise UpdateError.new(RejectionCode::STATE_CORRUPT,
                "updates/lock has no owner record: #{dir}")
            end
            if holder.host == host && holder.pid == pid
              # 本属主重入：刷新属主记录（心跳语义留给 WP3），直接放行。
              write_atomic(dir / "owner.json", record.to_json)
              return
            end
            raise_lock_held(holder) if holder.host != host || Process.exists?(holder.pid)
            FileUtils.rm_r(dir) # 同主机死属主：回收后重建
          end
          begin
            Dir.mkdir(dir)
          rescue File::AlreadyExistsError
            # 与回收竞态：重读仍归属活动进程即按争用报错（属主已死则再回收）。
            holder = read_lock(root)
            raise_lock_held(holder) if holder && (holder.host != host || Process.exists?(holder.pid))
            raise UpdateError.new(RejectionCode::STATE_CORRUPT,
              "updates/lock vanished or is owned by an unknown holder")
          end
          write_atomic(dir / "owner.json", record.to_json)
        end

        # 争用即报错（fail-fast）：调用方（WP2 获取 / WP3 阶段转换）不等待、
        # 不轮询——下次检查周期重试；属主信息进错误供管理面展示（无秘密）。
        private def raise_lock_held(holder : LockRecord?) : NoReturn
          h = holder
          detail = h ? "host=#{h.host} pid=#{h.pid}" : "unknown"
          raise UpdateError.new("lock_held", "updates/lock is held by #{detail}")
        end

        def release_lock(root : Path, host : String, pid : Int32 = Process.pid.to_i32) : Nil
          dir = root / "updates" / "lock"
          return unless Dir.exists?(dir)
          holder = read_lock(root)
          return if holder && (holder.host != host || holder.pid != pid)
          FileUtils.rm_r(dir)
        end

        # 读属主记录（公开：update.status 观测与 spec 断言都用）。锁目录缺失 =
        # 无锁；owner.json 缺失或损坏 = corrupt（锁语义不明即 fail-closed）。
        def read_lock(root : Path) : LockRecord?
          dir = root / "updates" / "lock"
          return unless Dir.exists?(dir)
          path = dir / "owner.json"
          raise UpdateError.new(RejectionCode::STATE_CORRUPT,
            "updates/lock has no owner record: #{dir}") unless File.file?(path)
          parse_strict(LockRecord, path, File.read(path))
        rescue UpdateError
          raise UpdateError.new(RejectionCode::STATE_CORRUPT,
            "updates/lock is corrupt: #{dir}")
        end

        private def parse_strict(klass : T.class, path : Path, raw : String) : T forall T
          T.from_json(raw)
        rescue JSON::ParseException | JSON::SerializableError
          raise UpdateError.new(RejectionCode::STATE_CORRUPT,
            "#{path} is corrupt (invalid JSON, unknown keys or missing fields)")
        end
      end
    end
  end
end
