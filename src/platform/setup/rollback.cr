require "digest/sha256"
require "random/secure"
require "./staging"

# 回滚与原子写（M4x-Setup-WP1，#557；proposal §5.4/§5.5）。
#
# 单独成文件的理由：`Transaction#commit` 是「筹备→发布」的线性叙事，补偿是它的
# 逆序镜像，混在一起两边都难读；而且补偿必须在**任何**异常下都跑得动，所以它
# 只依赖回滚账本（`Journal`）与磁盘事实，不依赖提交路径的局部变量。
#
# 三条不做假的边界：
# 1. 只有「当前值仍是本次写的那个值」才回滚（compare-and-restore），被别人改过
#    就保留现值并报冲突；
# 2. 回滚后必须回读确认——`set` 调用成功不等于值已恢复；
# 3. 回滚不彻底时把残留写进 `Journal#residuals` 并保留提交标记，绝不声称已清理。
module Sebas
  module Platform
    module Setup
      # 一个渠道账号的 vault 写入意图与结果（#560）：与 provider 的单键记录
      # 并列，回滚时逐条 compare-and-restore。
      private struct VaultWrite
        getter namespace : String
        getter id : String
        getter name : String
        getter previous : String?
        getter digest : String
        property? written = false

        def initialize(@namespace : String, @id : String, @name : String,
                       @previous : String?, @digest : String)
        end

        def label : String
          "#{@namespace}/#{@id}/#{@name}"
        end
      end

      # 回滚账本：每个发布动作都先记账再执行，补偿只依据账本（不猜）。
      private class Journal
        property persona_target : Path?
        property? persona_created = false
        # 本次新建的目录（最深层在前）：回滚时只删仍为空的那些，别留下
        # 一个空的 agents/main/ 让「取消不改文件系统」变成半句真话。
        property created_dirs = [] of Path
        property original_config : String?
        property? config_published = false
        property published_config_digest : String?
        property vault_namespace : String?
        property vault_id : String?
        property vault_name : String?
        property vault_previous : String?
        property vault_writes : Array(VaultWrite) = [] of VaultWrite
        property? vault_written = false
        # 「打算写」与「写成功」必须分开记：`set` 可能在文件已落盘之后抛错，
        # 只靠 vault_written 会漏掉这种半途失败，把新密钥留在库里。
        property? vault_intent = false
        property new_secret_digest : String?
        property residuals = [] of String
      end

      # 逆序补偿 + 同目录原子写。`Transaction` include 本模块后与自身方法无异
      # （同仓库 `ManagePaths` / `GatewaySecrets` 的组织方式）。
      module Rollback
        # 逆序补偿：vault → 配置 → persona → 暂存区。
        # 返回 rollback 状态字符串（clean / conflict / partial / pending_recovery）。
        private def compensate(journal : Journal, staging : Staging, marker : Marker) : String
          state = "clean"
          state = restore_vault(journal, state)
          state = restore_config(journal, state)
          remove_persona(journal)
          if journal.residuals.empty?
            staging.cleanup
          else
            # 回滚没彻底做完：保留提交标记，让恢复流程（或人工）能接手。
            begin
              marker.advance("rollback_failed")
              staging.write_marker(marker)
            rescue ex
              journal.residuals << "could not update commit marker: #{ex.message}"
            end
          end
          state
        end

        private def restore_vault(journal : Journal, state : String) : String
          state = restore_channel_secrets(journal, state)
          restore_provider_secret(journal, state)
        end

        # 渠道账号秘密的逆序补偿：逐条 compare-and-restore，判据同样来自磁盘。
        private def restore_channel_secrets(journal : Journal, state : String) : String
          journal.vault_writes.reverse_each do |write|
            label = write.label
            @vault.reload!
            current = @vault.get(write.namespace, write.id, write.name)
            expected = write.digest
            unless current && expected && Digest::SHA256.hexdigest(current) == expected
              if write.written?
                journal.residuals << "vault entry #{label} was changed by another writer; " \
                                     "kept the current value (nothing to restore safely)"
                state = state == "clean" ? "conflict" : "partial"
              end
              next
            end
            state = restore_entry(journal, write.namespace, write.id, write.name,
              write.previous, label, state)
          end
          state
        end

        private def restore_provider_secret(journal : Journal, state : String) : String
          return state unless journal.vault_intent?

          namespace = journal.vault_namespace
          id = journal.vault_id
          name = journal.vault_name
          return "partial" unless namespace && id && name

          label = "#{namespace}/#{id}/#{name}"
          # 判据必须来自**磁盘事实**：`@entries` 是打开时的内存快照，另一个
          # 进程（另一个 gateway / 另一个 setup）写过的值在内存里看不见。拿旧
          # 快照判断会得出「还是我写的那个值」，然后把别人的新密钥整份覆盖。
          @vault.reload!
          current = @vault.get(namespace, id, name)
          expected = journal.new_secret_digest
          unless current && expected && Digest::SHA256.hexdigest(current) == expected
            # 值不是我们写的：若 set 成功过，说明被别人改掉了（报冲突）；若 set
            # 根本没成功，那就是什么都没落盘，静默跳过即可。
            if journal.vault_written?
              journal.residuals << "vault entry #{label} was changed by another writer; " \
                                   "kept the current value (nothing to restore safely)"
              return state == "clean" ? "conflict" : "partial"
            end
            return state
          end
          write_previous_secret(journal, namespace, id, name, label, state)
        end

        # compare-and-restore 的写回段：只回滚到本次保存的旧值，且写完必须
        # 回读确认——「调用了 set」不等于「值已恢复」。
        private def write_previous_secret(journal : Journal, namespace : String, id : String,
                                          name : String, label : String, state : String) : String
          restore_entry(journal, namespace, id, name, journal.vault_previous, label, state)
        end

        private def restore_entry(journal : Journal, namespace : String, id : String,
                                  name : String, previous_value : String?, label : String,
                                  state : String) : String
          begin
            @hooks.fire("restore_vault")
            if previous = previous_value
              @vault.set(namespace, id, name, previous)
            else
              @vault.delete(namespace, id, name)
            end
          rescue ex
            journal.residuals << "vault entry #{label} could not be restored: #{ex.message}"
            return "partial"
          end
          @vault.reload!
          restored = @vault.get(namespace, id, name)
          previous = previous_value
          unless previous ? restored == previous : restored.nil?
            journal.residuals << "vault entry #{label} does not read back as its previous value"
            return "partial"
          end
          state
        end

        private def restore_config(journal : Journal, state : String) : String
          return state unless journal.config_published?

          current = Transaction.file_digest(@config_path)
          unless current == journal.published_config_digest
            journal.residuals << "config #{@config_path} was changed by another writer; kept the current file"
            return state == "clean" ? "conflict" : "partial"
          end
          begin
            @hooks.fire("restore_config")
            if original = journal.original_config
              write_atomic(@config_path, original, perm: 0o600)
              unless Transaction.file_digest(@config_path) == Digest::SHA256.hexdigest(original)
                journal.residuals << "config #{@config_path} does not read back as its previous bytes"
                return "partial"
              end
            else
              File.delete(@config_path) if File.exists?(@config_path)
              if File.exists?(@config_path)
                journal.residuals << "config #{@config_path} could not be removed (it did not exist before this run)"
                return "partial"
              end
            end
          rescue ex
            journal.residuals << "config #{@config_path} could not be restored: #{ex.message}"
            return "partial"
          end
          state
        end

        private def remove_persona(journal : Journal) : Nil
          target = journal.persona_target
          # 文件只在「本次确实写成了」时删：写失败时磁盘上的文件可能是用户的。
          if journal.persona_created? && target && File.exists?(target)
            File.delete(target)
          end
          # 目录回收与文件是否写成无关：`Dir.mkdir_p` 之后 `File.write` 失败时
          # `persona_created` 仍为假，但空 `agents/main/` 已经是本次建的。
          # 只删仍为空的层级（最深层在前），别拆别人的文件树。
          journal.created_dirs.each do |dir|
            break unless Dir.exists?(dir) && Dir.children(dir).empty?

            Dir.delete(dir)
          end
        rescue ex : File::Error
          journal.residuals << "persona #{journal.persona_target} could not be removed: #{ex.message}"
        end

        # 目标目录下尚不存在的层级（最深层在前），建目录前先记账。
        private def missing_dirs(path : Path) : Array(Path)
          missing = [] of Path
          current = path
          while !Dir.exists?(current)
            missing << current
            parent = current.parent
            break if parent == current

            current = parent
          end
          missing
        end

        # 同目录 temp + fsync + rename：发布要么是旧字节、要么是新字节，不会
        # 出现半截文件（掉电顺序：temp 内容 → rename → 目录项）。
        private def write_atomic(path : Path, content : String, perm : Int32) : Nil
          Dir.mkdir_p(path.parent)
          temp = path.parent / ".#{path.basename}.setup-#{Random::Secure.hex(4)}"
          begin
            File.write(temp, content, perm: perm)
            File.open(temp, "r+", &.fsync)
            File.rename(temp, path)
            Staging.sync_directory_entry(path.parent)
          rescue ex
            File.delete(temp) if File.exists?(temp)
            raise ex
          end
        end
      end
    end
  end
end
