require "digest/sha256"
require "file_utils"
require "../../log"
require "../keys/keys"
require "../keys/vault"
# `Keys.platform_keyring` 在 Windows 上实例化 `WinCredentialStore`：单独 require
# 本文件的调用方（spec、未来的 CLI 子命令）必须能编过，不能依赖 `sebas.cr`
# 的 `platform/**` 通配把它们带进来。
require "../keys/win_credential_manager"
require "./answers"
require "./lock"
require "./staging"
require "./transaction"

# 一次 setup 运行的会话（M4x-Setup-WP1，#557；proposal §5）。
#
# 会话负责 proposal 里「启动快照 + 锁覆盖整段临界区」那一半：
# `Session.open` 先取 data_dir 级排他锁、再拍配置与 vault 的基线快照；之后
# `commit` 用同一基线做提交前的外部修改检测；`abort`（取消/EOF）只放锁、
# 绝不碰正式文件（§6：只有完整提交成功才返回 0）。
#
# data_dir 的解析**不在本类里做**：显式 `--config` 口径下，调用方复用
# `Config::PathContext.resolve_data_dir`（setup 不另写根目录推导规则，§2）。
module Sebas
  module Platform
    module Setup
      SessionLog = ::Sebas::Log.for("setup.session")

      class Session
        getter config_path : Path
        getter data_dir : Path
        getter vault : Keys::EncryptedFileVault
        getter baseline : Baseline
        getter lock : Lock
        getter pending : Pending?
        getter? closed : Bool

        @closed = false

        private def initialize(@config_path : Path, @data_dir : Path,
                               @vault : Keys::EncryptedFileVault, @baseline : Baseline,
                               @lock : Lock, @pending : Pending?)
        end

        # 打开会话：取锁 → 拍快照 → 探测未完成事务。
        # 取锁失败（别人正在跑 / 崩溃残留）抛 `LockHeld`，调用方决定等待或报错。
        def self.open(config_path : String | Path, data_dir : String | Path,
                      vault : Keys::EncryptedFileVault,
                      wait : Time::Span = 5.seconds,
                      now : Time = Time.utc) : Session
          path = Path[config_path].expand
          dir = Path[data_dir].expand
          marker = Staging.marker_path(path.parent)
          lock = Lock.acquire(dir, marker, wait: wait, now: now)
          begin
            baseline = Baseline.capture(path, vault.file, now)
            pending = Staging.pending(path.parent)
            if pending
              SessionLog.warn { "unfinished setup transaction detected at #{pending.path}" }
            end
            new(path, dir, vault, baseline, lock, pending)
          rescue ex
            lock.release(prune: true)
            raise ex
          end
        end

        # 便捷入口：按 gateway 的同一取法打开 `<data_dir>/secrets.vault`
        # （OS keyring → 0600 主密钥文件降级），供 WP2/WP3 直接调用。
        # 主密钥来源必须与 gateway 同一个（`Keys.platform_keyring`）——两边各写
        # 一份宏，一次漂移就会让 setup 写的密文 gateway 解不开。
        def self.open_with_default_vault(config_path : String | Path, data_dir : String | Path,
                                         wait : Time::Span = 5.seconds,
                                         now : Time = Time.utc,
                                         keyring = Keys.platform_keyring) : Session
          dir = Path[data_dir].expand
          vault = Keys::EncryptedFileVault.open(dir / "secrets.vault", keyring)
          open(config_path, dir, vault, wait: wait, now: now)
        end

        # 残留事务时必须先恢复：在残缺状态上再提交一次只会把两份改动混在一起。
        def pending_recovery? : Bool
          !@pending.nil?
        end

        def commit(answers : Answers, hooks : Transaction::Hooks = Transaction::Hooks.new,
                   now : Time = Time.utc) : Outcome
          if pending = @pending
            return Outcome.new(ready: false, steps: [] of String,
              errors: ["a previous setup transaction is incomplete (#{pending.path}); " \
                       "run Setup::Recovery before committing again"],
              warnings: [] of String, notes: [] of String, verified: [] of String,
              residuals: [] of String, rollback: nil,
              pending_marker: pending.path)
          end
          Transaction.new(@config_path, @data_dir, @vault, @baseline,
            hooks: hooks, now: now).commit(answers)
        end

        # 取消/EOF：只放锁，不写任何正式文件（§6 退出码非零由调用方决定）。
        def abort : Nil
          return if @closed

          @closed = true
          @lock.release(prune: true)
        end

        # 提交走完后释放锁；data_dir 保留（它现在装着 vault 与配置引用的数据）。
        def close : Nil
          return if @closed

          @closed = true
          @lock.release(prune: false)
        end
      end
    end
  end
end
