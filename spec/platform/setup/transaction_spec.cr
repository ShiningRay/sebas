# spec-external-ok: OpenAI 端点是事务写入的配置值，vault 与文件桩，不发请求
require "spec"
require "file_utils"
require "yaml"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"

# 提交事务：暂存 / 校验 / 发布 / 补偿 + 外部并发修改（M4x-Setup-WP1，#557；
# proposal §5、§8.2）。
private record SetupTxEnv,
  root : Path,
  config_path : Path,
  data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault

private def setup_tx_env(name : String) : SetupTxEnv
  root = Path[Dir.tempdir, "sebas-setup-tx", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  config_path = root / "cfg" / "config.yaml"
  data_dir = root / "data"
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
  SetupTxEnv.new(root, config_path, data_dir, vault)
end

private def setup_tx_answers(key : String? = "sk-tx-secret",
                             model : String = "deepseek-chat") : ::Sebas::Platform::Setup::Answers
  answers = ::Sebas::Platform::Setup::Answers.parse(
    %({"provider":{"id":"deepseek"},"model":"#{model}","agent":{"id":"main"}}))
  key ? answers.with_credential(key) : answers
end

private def setup_tx_transaction(env : SetupTxEnv,
                                 hooks : ::Sebas::Platform::Setup::Transaction::Hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new)
  ::Sebas::Platform::Setup::Transaction.open(env.config_path, env.data_dir, env.vault, hooks: hooks)
end

VALID_EXISTING_CONFIG = <<-YAML
  providers:
    openai:
      protocol: openai-compatible
      base_url: https://api.openai.com/v1
  agents:
    other:
      provider: openai
      model: gpt-4o
  plugins:
    dir: ./plugins
  YAML

# 半途失败的 vault：`set` 先把值写进文件、再抛错。这是「值已落盘但账本没记
# 成功」的进程内版本，回滚必须靠磁盘回读把它捞回来。
private class SetupLateBoomVault < ::Sebas::Platform::Keys::EncryptedFileVault
  # 只炸前 N 次：回滚自己也要调用 set，不计数会把回滚也炸掉，测不到真正的情形。
  property burst_remaining = 0

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    super
    return unless burst_remaining > 0

    self.burst_remaining = burst_remaining - 1
    raise "injected failure after the vault write"
  end
end

# 记录「写 vault 那一刻提交标记长什么样」的探针：用来钉住「意图先于事实」的
# 写入顺序。顺序反了的话，这一刻标记还停在 config_published、vault_keys 为空。
private class SetupOrderProbeVault < ::Sebas::Platform::Keys::EncryptedFileVault
  property marker_at_write : String?

  def initialize(path : Path, key : Bytes, @marker_path : Path)
    super(path, key)
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @marker_at_write = File.exists?(@marker_path) ? File.read(@marker_path) : "(missing)"
    super
  end
end

describe "setup transaction (M4x-Setup-WP1 #557)" do
  it "publishes a non-secret config, a minimal persona and the vault key" do
    env = setup_tx_env("happy")
    outcome = setup_tx_transaction(env).commit(setup_tx_answers("sk-happy-secret"))

    outcome.ready.should be_true
    outcome.errors.should be_empty
    outcome.steps.should eq(["staged", "persona_published", "config_published", "vault_written", "verified"])
    outcome.verified.size.should be >= 2

    yaml = File.read(env.config_path)
    yaml.should_not contain("sk-happy-secret")
    yaml.should_not contain("api_key")
    parsed = YAML.parse(yaml)
    parsed["agents"]["main"]["model"].as_s.should eq("deepseek-chat")
    parsed["bindings"][0]["channel"].as_s.should eq("tui")

    persona = Path[parsed["agents"]["main"]["persona_file"].as_s]
    File.exists?(persona).should be_true
    File.read(persona).should contain("个人助手")

    env.vault.get("provider", "deepseek", "api_key").should eq("sk-happy-secret")
    outcome.to_s.should_not contain("sk-happy-secret")
    # 暂存区在成功后被清理
    Dir.exists?(env.config_path.parent / ".sebas-setup").should be_false
    FileUtils.rm_rf(env.root)
  end

  it "reuses an existing valid config and stays idempotent on re-run" do
    env = setup_tx_env("reuse")
    Dir.mkdir_p(env.config_path.parent)
    File.write(env.config_path, VALID_EXISTING_CONFIG)

    outcome = setup_tx_transaction(env).commit(setup_tx_answers)
    outcome.ready.should be_true
    parsed = YAML.parse(File.read(env.config_path))
    parsed["plugins"]["dir"].as_s.should eq("./plugins")
    parsed["agents"]["other"]["model"].as_s.should eq("gpt-4o")

    first_bytes = File.read(env.config_path)
    persona = Path[parsed["agents"]["main"]["persona_file"].as_s]
    first_persona = File.read(persona)

    again = setup_tx_transaction(env).commit(setup_tx_answers)
    again.ready.should be_true
    again.notes.any?(&.includes?("already exists")).should be_true
    File.read(env.config_path).should eq(first_bytes)
    File.read(persona).should eq(first_persona)
    FileUtils.rm_rf(env.root)
  end

  it "does not overwrite an invalid existing config" do
    env = setup_tx_env("invalid")
    Dir.mkdir_p(env.config_path.parent)
    invalid = "agents:\n  broken:\n    model: \"\"\n"
    File.write(env.config_path, invalid)

    outcome = setup_tx_transaction(env).commit(setup_tx_answers)
    outcome.ready.should be_false
    outcome.errors.first.should contain("failed validation")
    File.read(env.config_path).should eq(invalid) # 非法配置不被覆盖
    # persona 是本次新建的，失败后要删掉
    Dir.exists?(env.config_path.parent / "agents").should be_false
    Dir.exists?(env.config_path.parent / ".sebas-setup").should be_false
    FileUtils.rm_rf(env.root)
  end

  it "restores previous config bytes when a later stage fails" do
    env = setup_tx_env("restore")
    Dir.mkdir_p(env.config_path.parent)
    File.write(env.config_path, VALID_EXISTING_CONFIG)
    original = File.read(env.config_path)

    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) { raise "injected failure" if step == "after_config_publish" })
    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)

    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    outcome.residuals.should be_empty
    File.read(env.config_path).should eq(original)
    Dir.exists?(env.config_path.parent / ".sebas-setup").should be_false
    FileUtils.rm_rf(env.root)
  end

  it "removes a config it created when a later stage fails" do
    env = setup_tx_env("remove")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) { raise "injected failure" if step == "after_config_publish" })
    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)

    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  it "compare-and-restores the previous vault value when a later stage fails" do
    env = setup_tx_env("vault-restore")
    env.vault.set("provider", "deepseek", "api_key", "sk-previous")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) { raise "injected failure" if step == "after_vault_write" })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    env.vault.get("provider", "deepseek", "api_key").should eq("sk-previous")
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  it "deletes a vault entry it created when a later stage fails" do
    env = setup_tx_env("vault-delete")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) { raise "injected failure" if step == "after_vault_write" })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)
    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    env.vault.get("provider", "deepseek", "api_key").should be_nil
    FileUtils.rm_rf(env.root)
  end

  it "refuses to clobber a vault value another writer changed (compare-and-restore)" do
    env = setup_tx_env("vault-conflict")
    env.vault.set("provider", "deepseek", "api_key", "sk-previous")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) {
        if step == "after_vault_write"
          env.vault.set("provider", "deepseek", "api_key", "sk-someone-else")
          raise "injected failure"
        end
      })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_false
    outcome.rollback.should eq("conflict")
    outcome.residuals.any?(&.includes?("changed by another writer")).should be_true
    outcome.pending_marker.should_not be_nil
    env.vault.get("provider", "deepseek", "api_key").should eq("sk-someone-else")
    FileUtils.rm_rf(env.root)
  end

  # 关键回归：外部写者是**另一个进程**，本实例的 `@entries` 看不到他的写入。
  # 判据若走内存快照，就会把别人刚写的密钥整份覆盖掉。
  it "detects a concurrent writer through a separate vault instance" do
    env = setup_tx_env("vault-other-process")
    env.vault.set("provider", "deepseek", "api_key", "sk-previous")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) {
        if step == "after_vault_write"
          other = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
          other.set("provider", "deepseek", "api_key", "sk-from-other-process")
          raise "injected failure"
        end
      })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_false
    outcome.rollback.should eq("conflict")
    # 另一个进程写进去的值必须还在
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    reader.get("provider", "deepseek", "api_key").should eq("sk-from-other-process")
    FileUtils.rm_rf(env.root)
  end

  # 发布 vault 前必须再核一次基线：主 guard 与整份重写之间有窗口（配置已发布、
  # vault 还没写），这期间别人写进 vault 的条目会被整份重写抹掉。
  it "re-checks the vault right before overwriting it" do
    env = setup_tx_env("vault-window")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) {
        if step == "after_config_publish"
          other = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
          other.set("provider", "openai", "api_key", "sk-written-after-guard")
        end
      })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_false
    outcome.errors.first.should contain("vault")
    # 别人写的条目原样保留，且没有产生一半新一半旧的配置
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
    reader.get("provider", "openai", "api_key").should eq("sk-written-after-guard")
    reader.get("provider", "deepseek", "api_key").should be_nil
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  # 目录已建、文件写入失败：空 agents/main/ 也要回收，不能留下半句真话。
  it "removes directories it created when the persona write fails" do
    env = setup_tx_env("persona-write-fail")
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) { raise "injected persona write failure" if step == "before_persona_write" })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)
    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    Dir.exists?(env.config_path.parent / "agents").should be_false
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  it "aborts before publishing when the config changed during the questions" do
    env = setup_tx_env("concurrent")
    session = ::Sebas::Platform::Setup::Session.open(env.config_path, env.data_dir, env.vault)
    Dir.mkdir_p(env.config_path.parent)
    File.write(env.config_path, VALID_EXISTING_CONFIG)

    outcome = session.commit(setup_tx_answers)
    session.close

    outcome.ready.should be_false
    outcome.errors.first.should contain("changed while setup was running")
    File.read(env.config_path).should eq(VALID_EXISTING_CONFIG)
    File.exists?(env.config_path.parent / "agents").should be_false
    FileUtils.rm_rf(env.root)
  end

  # 半途失败：值已写进 vault 之后 `set` 抛错。回滚不能只看「set 调用成功」，
  # 必须回读磁盘确认，否则新密钥会留在库里而配置被恢复成旧字节。
  it "rolls back a vault write whose call failed after landing" do
    root = Path[Dir.tempdir, "sebas-setup-tx", "late-boom-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(root)
    data_dir = root / "data"
    Dir.mkdir_p(data_dir)
    key = Random::Secure.random_bytes(32)
    vault_path = data_dir / "secrets.vault"
    vault = SetupLateBoomVault.new(vault_path, key)
    vault.set("provider", "deepseek", "api_key", "sk-previous")
    vault.burst_remaining = 1

    outcome = ::Sebas::Platform::Setup::Transaction.open(root / "cfg" / "config.yaml", data_dir, vault)
      .commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_false
    outcome.rollback.should eq("clean")
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.new(vault_path, key)
    reader.get("provider", "deepseek", "api_key").should eq("sk-previous")
    File.exists?(root / "cfg" / "config.yaml").should be_false
    FileUtils.rm_rf(root)
  end

  # 崩溃窗口的正向钉子：写 vault **之前**，提交标记里就必须已经有意图。
  # 只钉恢复侧的解释不够——把顺序改回去，恢复侧用例仍然会绿。
  it "records the vault intent in the commit marker before writing the vault" do
    root = Path[Dir.tempdir, "sebas-setup-tx", "order-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(root)
    data_dir = root / "data"
    config_dir = root / "cfg"
    Dir.mkdir_p(data_dir)
    key = Random::Secure.random_bytes(32)
    marker_path = ::Sebas::Platform::Setup::Staging.marker_path(config_dir)
    vault = SetupOrderProbeVault.new(data_dir / "secrets.vault", key, marker_path)

    outcome = ::Sebas::Platform::Setup::Transaction.open(config_dir / "config.yaml", data_dir, vault)
      .commit(setup_tx_answers("sk-order-secret"))
    outcome.ready.should be_true

    seen = vault.marker_at_write || ""
    seen.should_not eq("(missing)")
    marker = JSON.parse(seen)
    marker["state"].as_s.should eq("vault_writing")
    keys = marker["vault_keys"].as_a
    keys.size.should eq(1)
    keys[0]["id"].as_s.should eq("deepseek")
    keys[0]["new_digest"].as_s.should_not eq("sk-order-secret")
    FileUtils.rm_rf(root)
  end

  # 基线必须按调用方实际打开的 vault 文件拍。历史实现自己拼
  # `data_dir/secrets.vault`：与 `@vault.file` 不是同一文件时，守卫要么静默失效
  # （两边都是 nil），要么在没有任何外部写者时误报「vault 已变」。
  it "takes the vault baseline from the vault's own file" do
    env = setup_tx_env("baseline-path")
    custom = env.root / "elsewhere" / "custom.vault"
    Dir.mkdir_p(custom.parent)
    key = Random::Secure.random_bytes(32)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(custom, key)
    vault.set("provider", "openai", "api_key", "sk-existing-elsewhere")

    outcome = ::Sebas::Platform::Setup::Transaction.open(env.config_path, env.data_dir, vault)
      .commit(setup_tx_answers("sk-new-value"))
    outcome.ready.should be_true
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.new(custom, key)
    reader.get("provider", "deepseek", "api_key").should eq("sk-new-value")
    reader.get("provider", "openai", "api_key").should eq("sk-existing-elsewhere")
    # 没有凭空在 data_dir 下建 vault 文件
    File.exists?(env.data_dir / "secrets.vault").should be_false
    FileUtils.rm_rf(env.root)
  end

  # 主 guard 之后、rename 之前还有窗口：这里注入外部写入，发布前的复核必须拦住，
  # 否则会拿旧快照覆盖别人的配置。钩子刻意放在**复核之前**，删掉复核才会红。
  it "re-checks the config right before renaming it into place" do
    env = setup_tx_env("config-window")
    Dir.mkdir_p(env.config_path.parent)
    File.write(env.config_path, VALID_EXISTING_CONFIG)
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) {
        if step == "before_config_recheck"
          File.write(env.config_path, "# written by someone else\n")
        end
      })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)
    outcome.ready.should be_false
    outcome.errors.first.should contain("changed just before publishing")
    # 别人的配置原样保留，本事务没有落盘自己的版本
    File.read(env.config_path).should eq("# written by someone else\n")
    FileUtils.rm_rf(env.root)
  end

  # 与 vault 同一条性质：rename 之前标记里就写着 config_publishing。
  it "records the config publishing intent in the marker before renaming" do
    env = setup_tx_env("order-config")
    marker_path = ::Sebas::Platform::Setup::Staging.marker_path(env.config_path.parent)
    observed = [] of String

    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(
      ->(step : String) {
        if step == "before_config_rename" && File.exists?(marker_path)
          observed << File.read(marker_path)
        end
      })

    outcome = setup_tx_transaction(env, hooks).commit(setup_tx_answers)
    outcome.ready.should be_true
    observed.size.should eq(1)
    JSON.parse(observed.first)["state"].as_s.should eq("config_publishing")
    FileUtils.rm_rf(env.root)
  end

  it "requires a credential or an existing vault entry" do
    env = setup_tx_env("no-key")
    outcome = setup_tx_transaction(env).commit(setup_tx_answers(nil))
    outcome.ready.should be_false
    outcome.errors.first.should contain("no credential provided")
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)

    env.vault.set("provider", "deepseek", "api_key", "sk-existing")
    reused = setup_tx_transaction(env).commit(setup_tx_answers(nil))
    reused.ready.should be_true
    reused.steps.should_not contain("vault_written")
    FileUtils.rm_rf(env.root)
  end

  it "refuses to start a second transaction over a pending commit marker" do
    env = setup_tx_env("pending-marker")
    Dir.mkdir_p(env.config_path.parent)
    staging = ::Sebas::Platform::Setup::Staging.create(env.config_path.parent, "tx")
    staging.write_marker(
      ::Sebas::Platform::Setup::Marker.new(txid: "tx", state: "staged", pid: Process.pid,
        host: System.hostname, started_at: Time.utc.to_s,
        config_path: env.config_path.to_s,
        persona_path: (env.config_path.parent / "agents/main/SOUL.md").to_s,
        persona_created: false, config_existed: false,
        original_config_file: ::Sebas::Platform::Setup::Staging::ORIGINAL_CONFIG,
        vault_keys: [] of ::Sebas::Platform::Setup::VaultKey, steps: [] of String))

    outcome = setup_tx_transaction(env).commit(setup_tx_answers)
    outcome.ready.should be_false
    outcome.errors.first.should contain("Setup::Recovery")
    outcome.pending_marker.should_not be_nil
    # 残留标记不能被新事务的 Staging.create 抹掉
    File.exists?(env.config_path.parent / ".sebas-setup" / "commit.json").should be_true
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  it "keeps the merge snapshot and review lines free of the secret" do
    env = setup_tx_env("snapshot")
    answers = setup_tx_answers("sk-snapshot-secret")
    merged = ::Sebas::Platform::Setup::Document.new(env.config_path.parent).merge(answers)

    merged.yaml.should_not contain("sk-snapshot-secret")
    answers.review_lines.join("\n").should_not contain("sk-snapshot-secret")
    merged.yaml.should contain("deepseek-chat")
    FileUtils.rm_rf(env.root)
  end
end
