require "json"
require "file_utils"
require "socket"
require "../../log"

# data_dir 级排他 setup 锁（M4x-Setup-WP1，#557；proposal §5「并发保护」）。
#
# 为什么锁 data_dir 而不是配置路径：同一个 vault 可能被多个配置路径引用
# （`sebas setup --config a.yaml` 与 `--config b.yaml` 指向同一 `data_dir`），
# 只锁配置路径挡不住这种并发。锁目录放在 data_dir 内，规范化后的 data_dir
# 相同即同一把锁。
#
# 崩溃接管口径（proposal §5）：持有者崩溃后**不盲目接管**——先核验 commit
# marker 与锁所有权；有未完成的提交事务时把 `recovery_required` 报给调用方，
# 交给恢复流程（`Setup::Recovery`），由人来选「恢复上次状态 / 放弃草稿」。
module Sebas
  module Platform
    module Setup
      LockLog = ::Sebas::Log.for("setup.lock")

      record Owner, pid : Int64, host : String, started_at : String, data_dir : String do
        def to_json(json : JSON::Builder) : Nil
          json.object do
            json.field "pid", pid
            json.field "host", host
            json.field "started_at", started_at
            json.field "data_dir", data_dir
          end
        end
      end

      # 锁被占用（有人正在跑 setup）。`owner` 为 nil 表示占用者信息不可读。
      class LockHeld < ::Exception
        getter owner : Owner?
        getter? recovery_required : Bool

        def initialize(@owner : Owner?, @recovery_required : Bool)
          super(LockHeld.message_for(@owner, @recovery_required))
        end

        def self.message_for(owner : Owner?, recovery : Bool) : String
          who = owner ? "pid=#{owner.pid} host=#{owner.host} since=#{owner.started_at}" : "owner unknown"
          if recovery
            "another setup run crashed while holding the lock (#{who}); " \
            "a pending commit transaction was found — run recovery before retrying"
          else
            "another setup run holds the data_dir lock (#{who})"
          end
        end
      end

      # 规范化后的 data_dir 上的排他锁。`acquire` 返回即持锁，调用方负责
      # `release`（setup 会话覆盖启动快照到最终验证的整段临界区）。
      class Lock
        DIR_NAME   = ".setup-lock"
        OWNER_FILE = "owner.json"

        getter path : Path
        getter owner : Owner?
        getter created_dirs : Array(Path)
        getter? took_over : Bool

        @released = false

        private def initialize(@path : Path, @owner : Owner?, @took_over : Bool,
                               @created_dirs : Array(Path))
        end

        # 获取锁：等待窗口内重试，超时报 `LockHeld`。`marker` 为提交标记路径
        # ——只有「持有者进程已死 且 没有未完成事务」才允许接管。
        def self.acquire(data_dir : Path, marker : Path,
                         wait : Time::Span = 5.seconds,
                         now : Time = Time.utc,
                         pid_alive : Proc(Int64, Bool)? = nil,
                         force_recovery : Bool = false) : Lock
          canonical = canonical_path(data_dir)
          created = create_missing_dirs(canonical)
          lock_dir = canonical / DIR_NAME
          alive = pid_alive || ->(pid : Int64) { process_alive?(pid) }
          deadline = Time.instant + wait
          took_over = false
          loop do
            acquired = begin
              Dir.mkdir(lock_dir)
              true
            rescue File::AlreadyExistsError
              false
            end
            unless acquired
              holder = read_owner(lock_dir)
              force = force_recovery && recovery_takeover_allowed?(holder, alive)
              if force || takeover_allowed?(holder, marker, alive)
                LockLog.warn { "taking over stale setup lock at #{lock_dir} (#{LockHeld.message_for(holder, false)})" }
                FileUtils.rm_rf(lock_dir)
                took_over = true
                next
              end
              recovery = !holder.nil? && marker_pending?(marker)
              raise LockHeld.new(holder, recovery) if Time.instant >= deadline

              sleep 50.milliseconds
              next
            end
            owner = Owner.new(Process.pid, System.hostname, now.to_s, canonical.to_s)
            File.write(lock_dir / OWNER_FILE, owner.to_json)
            return new(lock_dir, owner, took_over, created)
          end
        end

        # 规范化的绝对路径：最深已存在祖先取 realpath（解析符号链接），再把
        # 尚不存在的尾巴接回去——保证同一目录的不同写法（相对、带 `..`、
        # 符号链接）落到同一把锁上。
        def self.canonical_path(data_dir : Path) : Path
          path = data_dir.expand
          tail = [] of String
          current = path
          loop do
            if Dir.exists?(current)
              base = begin
                File.realpath(current)
              rescue
                current.to_s
              end
              result = Path[base]
              tail.reverse_each { |part| result = result / part }
              return result
            end
            parent = current.parent
            break if parent == current

            tail << current.basename
            current = parent
          end
          path
        end

        # 逐级建缺失目录并记录，release(prune: true) 时只删自己建的、且仍空的。
        # 返回顺序为「最深层在前」，正好是删除顺序。
        private def self.create_missing_dirs(path : Path) : Array(Path)
          missing = [] of Path
          current = path
          while !Dir.exists?(current)
            missing << current
            parent = current.parent
            break if parent == current

            current = parent
          end
          missing.reverse_each { |dir| Dir.mkdir(dir) }
          missing
        end

        private def self.read_owner(lock_dir : Path) : Owner?
          raw = File.read(lock_dir / OWNER_FILE)
          parsed = JSON.parse(raw)
          Owner.new(parsed["pid"].as_i, parsed["host"].as_s, parsed["started_at"].as_s,
            parsed["data_dir"].as_s)
        rescue File::Error | JSON::ParseException | KeyError | TypeCastError
          nil
        end

        private def self.process_alive?(pid : Int64) : Bool
          # EPERM 等「进程存在但无权发信号」的场合按存活处理（绝不误接管）；
          # `Process.exists?` 之外的异常一律保守当作存活。
          Process.exists?(pid)
        rescue
          true
        end

        # 接管判据：同机 + 持有者进程已死 + 没有未完成事务。
        # 别的机器上的持有者一律按存活处理（跨机 pid 不可比，误接管会双写）。
        private def self.takeover_allowed?(holder : Owner?, marker : Path,
                                           alive : Proc(Int64, Bool)) : Bool
          return false unless holder
          return false unless holder.host == System.hostname
          return false if alive.call(holder.pid)

          !marker_pending?(marker)
        end

        # 恢复流程专用：持有者已死即可接管，不看标记（标记正是它要处理的对象，
        # 由 `Setup::Recovery` 自己核验并报告）。跨机持有者仍然不接管。
        # owner 读不出来（崩溃时连 owner.json 都没写完）时也允许——否则这种
        # 锁目录会让仓库永久卡在「有锁、连恢复都进不去」。恢复是显式的人工选择。
        private def self.recovery_takeover_allowed?(holder : Owner?,
                                                    alive : Proc(Int64, Bool)) : Bool
          return true unless holder
          return false unless holder.host == System.hostname

          !alive.call(holder.pid)
        end

        private def self.marker_pending?(marker : Path) : Bool
          File.exists?(marker)
        end

        def released? : Bool
          @released
        end

        # 释放锁。`prune` 为真时顺带删除本次 acquire 建出来的空目录——setup
        # 被取消时不应留下一个空的 data_dir。
        def release(prune : Bool = false) : Nil
          return if @released

          @released = true
          FileUtils.rm_rf(@path)
          return unless prune

          @created_dirs.each do |dir|
            Dir.delete(dir) if Dir.exists?(dir) && Dir.children(dir).empty?
          rescue ex : File::Error
            LockLog.warn { "could not prune setup-created directory #{dir}: #{ex.message}" }
            break
          end
        end
      end
    end
  end
end
