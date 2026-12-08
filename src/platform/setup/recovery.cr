require "digest/sha256"
require "random/secure"
require "file_utils"
require "../keys/vault"
require "./lock"
require "./staging"
require "./transaction"

# 崩溃恢复（M4x-Setup-WP1，#557；proposal §5.4/§5.5）。
#
# 上次 setup 在提交临界区里被打断时，配置目录下会留下提交标记。本模块给用户
# 两个明确选择：「恢复上次状态」或「放弃草稿」——不自动选择（§5.5）。
#
# 三条不做假的边界：
# 1. vault 里已经写进去的新秘密**无法还原**：proposal §2 要求秘密只短暂留在
#    进程内存，标记里只有键名与摘要，旧值从未落盘。因此只要本次事务写过 vault，
#    恢复流程就拒绝把配置回滚成旧字节——那会让「旧配置 + 新密钥」静默错配；
#    它改为报告现状，让用户重跑 setup 覆盖。
# 2. 配置/persona 只在「磁盘上仍是本次写的内容」时回滚（compare-and-restore），
#    被别的写者改过就保留并报告冲突。
# 3. 标记读不出来时只报告，不动任何文件。
module Sebas
  module Platform
    module Setup
      RecoveryLog = ::Sebas::Log.for("setup.recovery")

      # 恢复结果：`blocked` 为真表示因 vault 已写入而拒绝回滚（需人工重跑）。
      record RecoveryOutcome,
        restored : Array(String),
        kept : Array(String),
        residuals : Array(String),
        blocked : Bool,
        marker_cleared : Bool do
        def ok? : Bool
          residuals.empty? && !blocked
        end

        def summary_lines : Array(String)
          lines = [] of String
          lines << (blocked ? "blocked=needs_rerun" : "blocked=false")
          lines << "marker_cleared=#{marker_cleared}"
          restored.each { |line| lines << "restored: #{line}" }
          kept.each { |line| lines << "kept: #{line}" }
          residuals.each { |line| lines << "residual: #{line}" }
          lines
        end

        def to_s(io : IO) : Nil
          io << summary_lines.join("\n")
        end
      end

      module Recovery
        extend self

        # 是否存在待恢复事务（只读探测，不做任何修改）。
        def pending?(config_dir : Path) : Bool
          !Staging.pending(config_dir).nil?
        end

        # 「恢复上次状态」：按标记把配置/persona 回滚，再清掉暂存区。
        def restore(config_dir : String | Path, data_dir : String | Path,
                    vault : Keys::EncryptedFileVault,
                    wait : Time::Span = 5.seconds,
                    now : Time = Time.utc) : RecoveryOutcome
          dir = Path[config_dir].expand
          lock = Lock.acquire(Path[data_dir].expand, Staging.marker_path(dir),
            wait: wait, now: now, force_recovery: true)
          begin
            restore_locked(dir, vault)
          ensure
            lock.release(prune: false)
          end
        end

        # 「放弃草稿」：只删暂存区，不动正式配置与 vault（标记一并删除）。
        def abandon(config_dir : String | Path, data_dir : String | Path,
                    wait : Time::Span = 5.seconds,
                    now : Time = Time.utc) : RecoveryOutcome
          dir = Path[config_dir].expand
          lock = Lock.acquire(Path[data_dir].expand, Staging.marker_path(dir),
            wait: wait, now: now, force_recovery: true)
          begin
            pending = Staging.pending(dir)
            return RecoveryOutcome.new([] of String, [] of String, [] of String, false, false) unless pending

            Staging.open(dir).tap(&.cleanup)
            RecoveryOutcome.new(["discarded the unfinished setup transaction"],
              ["published files were left untouched"], [] of String, false, true)
          ensure
            lock.release(prune: false)
          end
        end

        private def restore_locked(dir : Path, vault : Keys::EncryptedFileVault) : RecoveryOutcome
          restored = [] of String
          kept = [] of String
          residuals = [] of String
          pending = Staging.pending(dir)
          unless pending
            return RecoveryOutcome.new(restored, kept, residuals, false, false)
          end
          if pending.corrupt
            residuals << "commit marker #{pending.path} is unreadable; inspect the staging directory manually"
            return RecoveryOutcome.new(restored, kept, residuals, false, false)
          end

          marker = pending.marker
          unless marker
            residuals << "commit marker #{pending.path} carries no payload; inspect it manually"
            return RecoveryOutcome.new(restored, kept, residuals, false, false)
          end
          staging = Staging.open(dir)
          if reconcile_vault(marker, vault, kept)
            restored << "config was left as published because the vault cannot be rolled back"
            return RecoveryOutcome.new(restored, kept, residuals, true, false)
          end
          restore_config(marker, dir, staging, restored, kept, residuals)
          remove_persona(marker, staging, restored, kept, residuals)
          if residuals.empty?
            staging.cleanup
            restored << "staging area removed"
            return RecoveryOutcome.new(restored, kept, residuals, false, true)
          end
          RecoveryOutcome.new(restored, kept, residuals, false, false)
        end

        # vault 只核对不伪称还原。返回 true 表示「本次写过 vault 且值仍在」，
        # 调用方据此拒绝回滚配置（避免旧配置配新密钥）。
        private def reconcile_vault(marker : Marker, vault : Keys::EncryptedFileVault,
                                    kept : Array(String)) : Bool
          blocked = false
          # 崩溃现场是磁盘事实，内存快照可能属于崩溃前那次进程——重新读盘。
          vault.reload!
          marker.vault_keys.each do |key|
            current = vault.get(key.namespace, key.id, key.name)
            label = "#{key.namespace}/#{key.id}/#{key.name}"
            if current && Digest::SHA256.hexdigest(current) == key.new_digest
              blocked = true
              kept << "vault #{label} still holds the value written by the interrupted run " \
                      "(the previous value was never persisted: secrets stay in memory)"
            elsif current
              kept << "vault #{label} changed afterwards; left it untouched"
            else
              kept << "vault #{label} is empty; nothing to reconcile"
            end
          end
          blocked
        end

        private def restore_config(marker : Marker, dir : Path, staging : Staging,
                                   restored : Array(String), kept : Array(String),
                                   residuals : Array(String)) : Nil
          # `config_publishing` 是意图态：rename 可能还没发生。两种情况都要处理，
          # 否则「新配置已落盘、标记还停在 publishing/staged」会被当成无事发生。
          return unless publish_started?(marker)

          config_path = Path[marker.config_path]
          staged = staging.dir / Staging::STAGED_CONFIG
          unless File.exists?(staged)
            residuals << "staged config #{staged} is missing; cannot prove the published config is ours"
            return
          end
          original = staging.dir / marker.original_config_file
          unless digest_of(config_path) == digest_of(staged)
            note_untouched(marker, config_path, original, kept)
            return
          end
          if marker.config_existed?
            restore_original_config(config_path, original, restored, residuals)
          else
            remove_created_config(config_path, restored, residuals)
          end
        end

        private def publish_started?(marker : Marker) : Bool
          marker.reached?(MarkerState::CONFIG_PUBLISHING) || marker.reached?(MarkerState::CONFIG_PUBLISHED)
        end

        # 磁盘上不是我们发布的字节：要么 rename 没发生（还是原文，无事可做），
        # 要么被别人改过（保留并报告）。
        private def note_untouched(marker : Marker, config_path : Path, original : Path,
                                   kept : Array(String)) : Nil
          current = digest_of(config_path)
          unchanged = if marker.config_existed?
                        File.exists?(original) && current == digest_of(original)
                      else
                        current.nil?
                      end
          if unchanged
            kept << "config #{config_path} still holds its pre-crash bytes; nothing to roll back"
          else
            kept << "config #{config_path} was changed after the crash; left it untouched"
          end
        end

        private def restore_original_config(config_path : Path, original : Path,
                                            restored : Array(String), residuals : Array(String)) : Nil
          unless File.exists?(original)
            residuals << "original config bytes #{original} are missing; cannot restore"
            return
          end
          begin
            write_atomic(config_path, File.read(original))
            unless digest_of(config_path) == digest_of(original)
              residuals << "config #{config_path} does not read back as its previous bytes"
              return
            end
            restored << "config restored from #{original}"
          rescue ex
            residuals << "config #{config_path} could not be restored: #{ex.message}"
          end
        end

        private def remove_created_config(config_path : Path, restored : Array(String),
                                          residuals : Array(String)) : Nil
          begin
            File.delete(config_path) if File.exists?(config_path)
            if File.exists?(config_path)
              residuals << "config #{config_path} could not be removed (this run created it)"
            else
              restored << "removed the config created by the interrupted run"
            end
          rescue ex
            residuals << "config #{config_path} could not be removed: #{ex.message}"
          end
        end

        private def remove_persona(marker : Marker, staging : Staging, restored : Array(String),
                                   kept : Array(String), residuals : Array(String)) : Nil
          return unless marker.persona_created?

          target = Path[marker.persona_path]
          return unless File.exists?(target)

          staged = staging.dir / Staging::STAGED_PERSONA
          unless File.exists?(staged)
            residuals << "staged persona #{staged} is missing; cannot prove #{target} is ours"
            return
          end
          unless File.read(target) == File.read(staged)
            kept << "persona #{target} was edited after the crash; left it untouched"
            return
          end
          begin
            File.delete(target)
            prune_empty_dirs(target.parent, Path[marker.config_path].parent)
            restored << "removed the persona created by the interrupted run"
          rescue ex
            residuals << "persona #{target} could not be removed: #{ex.message}"
          end
        end

        # 只删仍为空、且仍在配置目录内的层级（最深层在前）。
        private def prune_empty_dirs(start : Path, stop : Path) : Nil
          current = start
          while current != stop && current.to_s.starts_with?(stop.to_s)
            break unless Dir.exists?(current) && Dir.children(current).empty?

            Dir.delete(current)
            current = current.parent
          end
        end

        private def digest_of(path : Path) : String?
          return unless File.exists?(path)

          Digest::SHA256.hexdigest(File.read(path))
        end

        private def write_atomic(path : Path, content : String) : Nil
          temp = path.parent / ".#{path.basename}.recovery-#{Random::Secure.hex(4)}"
          File.write(temp, content, perm: 0o600)
          File.open(temp, "r+", &.fsync)
          File.rename(temp, path)
        rescue ex
          File.delete(temp) if temp && File.exists?(temp)
          raise ex
        end
      end
    end
  end
end
