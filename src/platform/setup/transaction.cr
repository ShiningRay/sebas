require "json"
require "digest/sha256"
require "file_utils"
require "socket"
require "random/secure"
require "../../log"
require "../config/loader"
require "../keys/vault"
require "./answers"
require "./document"
require "./rollback"
require "./staging"

# 提交事务（M4x-Setup-WP1，#557；proposal §5）。
#
# 阶段固定为「筹备 → 暂存 → 校验 → 发布 → 补偿」：
#   1. 筹备：合并文档（冲突在写任何文件之前就报出来）与 persona 计划；
#   2. 暂存：全部新文件写进配置目录同级私有暂存区（0600），并落提交标记；
#   3. 校验：从**暂存**YAML 走 `Config::Loader.from_content`（persona/provider/
#      binding 全部复用既有校验），再核对配置与 vault 没在问答期间被外部改动；
#   4. 发布：配置用同目录 temp + fsync + atomic rename；秘密以
#      `("provider", id, "api_key")` 写进 gateway 用的同一个 vault；
#   5. 补偿：任一阶段失败都按「vault → 配置 → persona」逆序回滚，回滚本身
#      失败时把残留写进 `Outcome#residuals` 并保留提交标记——绝不声称已清理。
#
# 秘密口径：明文只存在于本次调用的局部变量与 `Answers`；提交标记只记键名与
# 新值的 SHA-256，`Outcome` 不含任何秘密。
module Sebas
  module Platform
    module Setup
      TxLog = ::Sebas::Log.for("setup.tx")

      # 启动快照（proposal §5：问答期间被外部修改时提交前失败，不基于旧快照覆盖）。
      #
      # vault 侧基线必须按**调用方实际打开的 vault 文件**来拍，不能自己拼一个
      # `data_dir/secrets.vault`：两边不是同一个文件时，守卫要么静默失效
      # （两个 nil 相等），要么在没有任何外部写者时误报「vault 已变」。
      record Baseline, config_digest : String?, vault_digest : String?, captured_at : Time do
        def self.capture(config_path : Path, vault_path : Path, now : Time = Time.utc) : Baseline
          new(Transaction.file_digest(config_path), Transaction.file_digest(vault_path), now)
        end

        # 摘要对比判据只有一份：setup 事务与扫码落地服务共用，错误文本各自决定。
        def config_changed?(config_path : Path) : Bool
          Transaction.file_digest(config_path) != @config_digest
        end

        def vault_changed?(vault_path : Path) : Bool
          Transaction.file_digest(vault_path) != @vault_digest
        end
      end

      # 提交结果（脱敏）：只有路径、步骤名、警告与计数。
      # `ready` 只有在发布完成且最终从正式路径回读通过时才为真。
      record Outcome,
        ready : Bool,
        steps : Array(String),
        errors : Array(String),
        warnings : Array(String),
        notes : Array(String),
        verified : Array(String),
        residuals : Array(String),
        rollback : String?,
        pending_marker : Path? do
        def summary_lines : Array(String)
          lines = [] of String
          lines << "ready=#{ready}"
          lines << "steps=#{steps.join(",")}" unless steps.empty?
          lines << "verified=#{verified.join("; ")}" unless verified.empty?
          lines << "rollback=#{rollback}" if rollback
          errors.each { |error| lines << "error: #{error}" }
          warnings.each { |warning| lines << "warning: #{warning}" }
          notes.each { |note| lines << "note: #{note}" }
          residuals.each { |residual| lines << "residual: #{residual}" }
          lines << "pending recovery marker: #{pending_marker}" if pending_marker
          lines
        end

        def to_s(io : IO) : Nil
          io << summary_lines.join("\n")
        end
      end

      # 提交事务。调用方必须已持有 data_dir 锁（`Setup::Session` 负责）。
      class Transaction
        include Rollback

        PERSONA_BODY = <<-MD
          # 个人助手

          你是一个可靠、克制、直接的个人助手。
          优先确认事实再给结论；不确定时明说缺什么信息，不编造。
          涉及删除、发送、付款等不可逆动作前先征求确认。
          MD

        # 故障/时序注入点：按步骤名回调，测试用它模拟任一阶段失败或外部写入。
        record Hooks, at : Proc(String, Nil)? = nil do
          def fire(step : String) : Nil
            at.try(&.call(step))
          end
        end

        getter config_path : Path
        getter config_dir : Path
        getter data_dir : Path
        getter vault : Keys::EncryptedFileVault
        getter vault_path : Path

        def initialize(@config_path : Path, @data_dir : Path,
                       @vault : Keys::EncryptedFileVault,
                       @baseline : Baseline,
                       @hooks : Hooks = Hooks.new, @now : Time = Time.utc)
          @config_path = @config_path.expand
          @config_dir = @config_path.parent
          @data_dir = @data_dir.expand
          # 以 vault 实例自己住的文件为准，而不是再拼一次 "secrets.vault"：
          # 拿错文件会让基线核对形同虚设。
          @vault_path = @vault.file
        end

        # 独立使用（无会话）时的入口：就地拍基线快照再建事务。会话路径走
        # `Session#commit`，用**启动时**拍的快照，才能发现问答期间的改动。
        def self.open(config_path : String | Path, data_dir : String | Path,
                      vault : Keys::EncryptedFileVault,
                      hooks : Hooks = Hooks.new, now : Time = Time.utc) : Transaction
          path = Path[config_path].expand
          dir = Path[data_dir].expand
          new(path, dir, vault, Baseline.capture(path, vault.file, now), hooks: hooks, now: now)
        end

        def self.file_digest(path : Path) : String?
          return unless File.exists?(path)

          Digest::SHA256.hexdigest(File.read(path))
        end

        def commit(answers : Answers) : Outcome
          steps = [] of String
          errors = [] of String
          warnings = [] of String
          notes = [] of String
          verified = [] of String
          # 原文只在“文件确实存在”时才记：不存在与空文件是两种不同的回滚动作
          # （删掉 vs 写回空内容）。
          original = File.exists?(@config_path) ? File.read(@config_path) : nil

          merge = begin
            Document.new(@config_dir, original || "").merge(answers)
          rescue ex : AnswerError
            return Outcome.new(ready: false, steps: steps, errors: ex.problems,
              warnings: warnings, notes: notes, verified: verified,
              residuals: [] of String, rollback: nil, pending_marker: nil)
          end
          warnings.concat(merge.warnings)
          notes.concat(merge.notes)
          persona = Document.persona_plan(answers, @config_dir)

          secret = answers.credential
          errors.concat(preflight(answers, persona, secret))
          unless errors.empty?
            return Outcome.new(ready: false, steps: steps, errors: errors,
              warnings: warnings, notes: notes, verified: verified,
              residuals: [] of String, rollback: nil, pending_marker: nil)
          end

          journal = Journal.new
          journal.original_config = original
          journal.persona_target = persona.target
          # 暂存区按「一次只有一个事务」设计，`Staging.create` 会清空上一个
          # 残留：独立调用（不经过 Session）时必须自己拦一道，否则会静默
          # 抹掉待恢复的中间状态。
          if pending = Staging.pending(@config_dir)
            return Outcome.new(ready: false, steps: steps,
              errors: ["an interrupted setup transaction is pending (#{pending.path}); " \
                       "run Setup::Recovery before committing again"],
              warnings: warnings, notes: notes, verified: verified,
              residuals: [] of String, rollback: nil, pending_marker: pending.path)
          end
          staging = Staging.create(@config_dir, "#{@now.to_unix}-#{Process.pid}")
          marker = new_marker(answers, persona)

          begin
            staging.write(Staging::STAGED_CONFIG, merge.yaml)
            if original_content = journal.original_config
              staging.write(Staging::ORIGINAL_CONFIG, original_content)
            end
            marker.advance(MarkerState::STAGED)
            staging.write_marker(marker)
            steps << MarkerState::STAGED
            @hooks.fire("after_staging")

            publish_persona(persona, answers, journal, marker, staging, steps, notes)
            validate_staged(merge.yaml)
            verified << "staged config passed Config::Loader validation"
            @hooks.fire("after_validate")
            guard_external_changes

            publish_config(merge.yaml, journal, marker, staging)
            steps << MarkerState::CONFIG_PUBLISHED
            @hooks.fire("after_config_publish")

            publish_secret(answers, secret, journal, marker, staging, steps)
            publish_channel_secrets(answers, journal, marker, staging)
            publish_telegram_manager(answers, journal, marker, staging)
            @hooks.fire("after_vault_write")

            verify_final(answers, secret, verified)
            marker.advance(MarkerState::VERIFIED)
            staging.write_marker(marker)
            steps << MarkerState::VERIFIED
            staging.cleanup
            Outcome.new(ready: true, steps: steps, errors: errors, warnings: warnings,
              notes: notes, verified: verified, residuals: [] of String,
              rollback: nil, pending_marker: nil)
          rescue ex
            state = compensate(journal, staging, marker)
            errors << "commit failed: #{ex.message}"
            Outcome.new(ready: false, steps: steps, errors: errors, warnings: warnings,
              notes: notes, verified: verified, residuals: journal.residuals,
              rollback: state,
              pending_marker: journal.residuals.empty? ? nil : Staging.marker_path(@config_dir))
          end
        end

        # 写入前的失败面：秘密来源与 persona 可达性（都在动任何文件之前）。
        private def preflight(answers : Answers, persona : PersonaPlan,
                              secret : Secret?) : Array(String)
          errors = [] of String
          if secret.nil? && @vault.get("provider", answers.provider_id, "api_key").nil?
            errors << "no credential provided and the vault has no provider/#{answers.provider_id}/api_key entry; " \
                      "supply the key or point at an existing vault entry"
          end
          if persona.outside_config_dir && !File.exists?(persona.target)
            errors << "persona_file #{persona.target} does not exist and lies outside the config directory " \
                      "(setup never creates files there)"
          end
          errors
        end

        private def new_marker(answers : Answers, persona : PersonaPlan) : Marker
          Marker.new(txid: "#{@now.to_unix}-#{Process.pid}", state: MarkerState::STAGED,
            pid: Process.pid, host: System.hostname, started_at: @now.to_s,
            config_path: @config_path.to_s, persona_path: persona.target.to_s,
            persona_created: false, config_existed: File.exists?(@config_path),
            original_config_file: Staging::ORIGINAL_CONFIG,
            vault_keys: [] of VaultKey, steps: [] of String)
        end

        # persona 按「不存在才建」发布（§3.4：已有文件不覆盖）。
        private def publish_persona(persona : PersonaPlan, answers : Answers, journal : Journal,
                                    marker : Marker, staging : Staging, steps : Array(String),
                                    notes : Array(String)) : Nil
          if File.exists?(persona.target)
            notes << "persona #{persona.target} already exists (not overwritten)"
            @hooks.fire("persona_exists")
            return
          end
          raise AnswerError.new(["persona_file #{persona.target} must not be created outside the config directory"]) unless persona.create

          # 暂存一份 persona 原文：恢复流程要判断「磁盘上这份是不是本次写的」，
          # 否则删掉用户自己后来编辑的人格文件就是数据损失。
          staging.write(Staging::STAGED_PERSONA, PERSONA_BODY)
          journal.created_dirs = missing_dirs(persona.target.parent)
          Dir.mkdir_p(persona.target.parent)
          # 注入点：模拟「目录已建、文件写入失败」，用来证明空目录会被回收。
          @hooks.fire("before_persona_write")
          File.write(persona.target, PERSONA_BODY, perm: 0o600)
          journal.persona_created = true
          marker.persona_created = true
          marker.advance(MarkerState::PERSONA_PUBLISHED)
          staging.write_marker(marker)
          steps << MarkerState::PERSONA_PUBLISHED
          notes << "created minimal persona for agent #{answers.agent_id} at #{persona.target}"
          @hooks.fire("after_persona")
        end

        private def validate_staged(yaml : String) : Nil
          Config::Loader.from_content(yaml, @config_dir)
        rescue ex : Config::ConfigError
          raise ::Exception.new("staged config failed validation: #{ex.message}")
        end

        # 外部并发修改检测（§5）：配置或 vault 在问答期间变了就停手，不基于
        # 旧快照覆盖别人的改动。此时还什么都没发布，补偿只可能删自己建的 persona。
        private def guard_external_changes : Nil
          if @baseline.config_changed?(@config_path)
            raise ::Exception.new("config #{@config_path} changed while setup was running; " \
                                  "re-review the answers and retry (nothing was published)")
          end
          guard_vault_unchanged
        end

        # vault 单侧基线核对（配置已经由本事务发布时用这个，不能用整份 guard）。
        # 只在**本次事务还没写过 vault** 时核对基线：一旦自己写过，文件摘要
        # 必然变了，再拿旧基线比就是拿自己的写入当「外部并发修改」。
        private def guard_vault_before_own_write(journal : Journal) : Nil
          return if journal.vault_written?
          return if journal.vault_writes.any?(&.written?)

          guard_vault_unchanged
        end

        private def guard_vault_unchanged : Nil
          return unless @baseline.vault_changed?(@vault_path)

          raise ::Exception.new("vault #{@vault_path} changed while setup was running; " \
                                "re-review the answers and retry (nothing was published)")
        end

        private def publish_config(yaml : String, journal : Journal, marker : Marker,
                                   staging : Staging) : Nil
          Dir.mkdir_p(@config_dir)
          # 注入点：正好落在「主 guard 之后、rename 前复核之前」这段窗口里，
          # 用来证明发布前的复核真的在拦人（钩子放在复核之后等于没钉）。
          @hooks.fire("before_config_recheck")
          # 发布前最后一刻再核一次：guard 与 rename 之间还有一个窗口。
          if @baseline.config_changed?(@config_path)
            raise ::Exception.new("config #{@config_path} changed just before publishing; " \
                                  "re-review the answers and retry")
          end
          # 意图先于事实（同 vault 那段的理由）：先落 `config_publishing`，再
          # rename。否则崩在「配置已是新的、标记还停在 staged」的镜像窗口里，
          # 恢复流程什么都不做就报成功，把新配置留在盘上。
          marker.advance(MarkerState::CONFIG_PUBLISHING)
          staging.write_marker(marker)
          # 注入点：在 rename 之前观察标记，钉住「意图先于事实」的顺序。
          @hooks.fire("before_config_rename")
          write_atomic(@config_path, yaml, perm: 0o600)
          journal.config_published = true
          journal.published_config_digest = Digest::SHA256.hexdigest(yaml)
          marker.advance(MarkerState::CONFIG_PUBLISHED)
          staging.write_marker(marker)
        end

        private def publish_secret(answers : Answers, secret : Secret?, journal : Journal,
                                   marker : Marker, staging : Staging, steps : Array(String)) : Nil
          return if secret.nil?

          # 先 reload：`@entries` 是打开时的内存快照，问答期间别的进程可能写过
          # 同一份 vault。拿旧快照记 `existed`/`previous` 会让回滚判据失真。
          @vault.reload!
          previous = @vault.get("provider", answers.provider_id, "api_key")
          journal.vault_namespace = "provider"
          journal.vault_id = answers.provider_id
          journal.vault_name = "api_key"
          journal.vault_previous = previous
          journal.new_secret_digest = secret.digest
          # 顺序是安全属性，不是风格：**先把写入意图落进提交标记**（含新值摘要），
          # 再写 vault。反过来的话，崩在「vault 已写入、标记还没推进」的窗口里，
          # 恢复流程只看到 marker.vault_keys 为空，就会把配置回滚成旧字节 ——
          # 正是本条要禁止的「旧配置 + 新密钥」静默错配。
          marker.vault_keys << VaultKey.new("provider", answers.provider_id, "api_key",
            existed: !previous.nil?, new_digest: secret.digest)
          marker.advance(MarkerState::VAULT_WRITING)
          staging.write_marker(marker)
          # 发布前再核一次 vault 基线：guard_external_changes 之后到这里之间还有
          # 窗口，而 vault 写入是整份文件重写——不核会把别人刚写的条目抹掉。
          # （仍非严格 atomic：vault 层没有跨进程锁，这一点在 PR 里如实登记。）
          guard_vault_unchanged
          # 意图先于事实：`vault_intent` 在调用 set 之前就置位。`set` 可能在
          # 「文件已写、随后抛错」的半途失败里抛出，那时 `vault_written` 仍是
          # 假——靠补账本区分两种情形，「值到底是不是我们写的」由磁盘回读判断。
          journal.vault_intent = true
          @vault.set("provider", answers.provider_id, "api_key", secret.reveal)
          journal.vault_written = true
          marker.advance(MarkerState::VAULT_WRITTEN)
          staging.write_marker(marker)
          steps << MarkerState::VAULT_WRITTEN
        end

        # 渠道账号秘密（#560）：与 `publish_secret` 同一安全顺序——先落意图、
        # 再核基线、最后写值；回滚靠 `journal.vault_writes` 逐条比对。
        private def publish_channel_secrets(answers : Answers, journal : Journal,
                                            marker : Marker, staging : Staging) : Nil
          written = 0
          answers.channels.each do |account|
            account.secrets.each do |name, secret|
              next if journal.vault_writes.any? { |entry| entry.name == name && entry.id == account.id }

              guard_vault_before_own_write(journal)
              @vault.reload!
              previous = @vault.get(account.channel, account.id, name)
              write = VaultWrite.new(account.channel, account.id, name, previous, secret.digest)
              journal.vault_writes << write
              marker.vault_keys << VaultKey.new(account.channel, account.id, name,
                existed: !previous.nil?, new_digest: secret.digest)
              marker.advance(MarkerState::VAULT_WRITING)
              staging.write_marker(marker)
              write.written = true
              @vault.set(account.channel, account.id, name, secret.reveal)
              written += 1
            end
          end
          return if written.zero?

          marker.advance(MarkerState::VAULT_WRITTEN)
          staging.write_marker(marker)
        end

        # manager bot token（M10.2-WP8 #882）：与渠道账号同一安全顺序写
        # telegram/__manager__/bot_token；answers 只带 owner（非秘密）。
        private def publish_telegram_manager(answers : Answers, journal : Journal,
                                             marker : Marker, staging : Staging) : Nil
          manager = answers.telegram_manager
          return unless manager
          # answers.json 回放路径（restored）token 已在 vault——占位值绝不落盘。
          return if manager.restored

          guard_vault_before_own_write(journal)
          @vault.reload!
          previous = @vault.get("telegram", "__manager__", "bot_token")
          write = VaultWrite.new("telegram", "__manager__", "bot_token", previous, manager.token.digest)
          journal.vault_writes << write
          marker.vault_keys << VaultKey.new("telegram", "__manager__", "bot_token",
            existed: !previous.nil?, new_digest: manager.token.digest)
          marker.advance(MarkerState::VAULT_WRITING)
          staging.write_marker(marker)
          write.written = true
          @vault.set("telegram", "__manager__", "bot_token", manager.token.reveal)
          marker.advance(MarkerState::VAULT_WRITTEN)
          staging.write_marker(marker)
        end

        # 最终验证（§5.6）：从**正式路径**重新 Loader.load，并用同一个 vault
        # 回读本次写入的值——不能用「任意 key 可读」代替逐项确认。
        private def verify_final(answers : Answers, secret : Secret?, verified : Array(String)) : Nil
          Config::Loader.load(@config_path, @config_dir)
          verified << "config loads from the final path"
          # 回读同样走磁盘：内存快照证明不了「gateway 现在读得到」。
          @vault.reload!
          current = @vault.get("provider", answers.provider_id, "api_key")
          if secret
            raise ::Exception.new("vault readback mismatch for provider/#{answers.provider_id}/api_key") unless current == secret.reveal

            verified << "provider/#{answers.provider_id}/api_key reads back from the same vault"
          elsif current.nil?
            raise ::Exception.new("vault has no provider/#{answers.provider_id}/api_key after commit")
          end
          verify_channel_secrets(answers, verified)
        end

        private def verify_channel_secrets(answers : Answers, verified : Array(String)) : Nil
          accounts = answers.channels.select { |account| !account.secrets.empty? }
          return if accounts.empty?

          @vault.reload!
          accounts.each do |account|
            account.secrets.each do |name, secret|
              current = @vault.get(account.channel, account.id, name)
              unless current == secret.reveal
                raise ::Exception.new("vault readback mismatch for #{account.channel}/#{account.id}/#{name}")
              end
              verified << "#{account.channel}/#{account.id}/#{name} reads back from the same vault"
            end
          end
        end
      end
    end
  end
end
