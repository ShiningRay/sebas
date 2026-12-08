require "digest/sha256"
require "spec"
require "file_utils"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"

# setup 会话：锁 + 基线快照 + 取消不改正式文件（M4x-Setup-WP1，#557；proposal §5/§6）。
private def setup_scratch(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-setup-session", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

# 与 gateway 同一取法：EncryptedFileVault.open（keyring → 0600 主密钥文件降级）。
# 这样 spec 验证的正是「setup 写的密钥 gateway 能不能读出来」。
private def setup_vault_at(data_dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
  ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
end

private def setup_answers_with_key(key : String = "sk-session-secret") : ::Sebas::Platform::Setup::Answers
  ::Sebas::Platform::Setup::Answers.parse(
    %({"provider":{"id":"deepseek"},"model":"deepseek-chat","agent":{"id":"main"}})
  ).with_credential(key)
end

describe "setup session (M4x-Setup-WP1 #557)" do
  it "leaves the filesystem untouched when the user cancels" do
    root = setup_scratch("cancel")
    config_dir = root / "cfg"
    data_dir = root / "data"
    vault = setup_vault_at(data_dir)

    session = ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault)
    session.pending_recovery?.should be_false
    session.abort

    File.exists?(config_dir / "config.yaml").should be_false
    File.exists?(config_dir / "agents").should be_false
    File.exists?(data_dir / "secrets.vault").should be_false
    # 锁已释放
    Dir.exists?(data_dir / ".setup-lock").should be_false
    FileUtils.rm_rf(root)
  end

  it "serializes concurrent sessions on the same canonical data_dir" do
    root = setup_scratch("lock")
    config_dir = root / "cfg"
    data_dir = root / "data"
    Dir.mkdir_p(data_dir)
    vault = setup_vault_at(data_dir)

    first = ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault, wait: 200.milliseconds)
    expect_raises(::Sebas::Platform::Setup::LockHeld) do
      ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault, wait: 100.milliseconds)
    end
    first.abort
    FileUtils.rm_rf(root)
  end

  it "commits a config whose provider key the gateway can read from the same vault" do
    root = setup_scratch("commit")
    config_dir = root / "cfg"
    data_dir = root / "data"
    vault = setup_vault_at(data_dir)

    session = ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault)
    outcome = session.commit(setup_answers_with_key("sk-commit-secret"))
    session.close

    outcome.ready.should be_true
    outcome.errors.should be_empty
    outcome.steps.should contain("config_published")
    outcome.steps.should contain("vault_written")
    outcome.verified.any?(&.includes?("reads back from the same vault")).should be_true
    File.exists?(config_dir / "config.yaml").should be_true
    File.read(config_dir / "config.yaml").should_not contain("sk-commit-secret")

    # 用同一主密钥重开 vault（= gateway 的读法），密钥必须一致
    reopened = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
    reopened.get("provider", "deepseek", "api_key").should eq("sk-commit-secret")
    outcome.to_s.should_not contain("sk-commit-secret")
    FileUtils.rm_rf(root)
  end

  it "opens the same vault the gateway would use through the default-vault entry point" do
    root = setup_scratch("default-vault")
    config_dir = root / "cfg"
    data_dir = root / "data"

    session = ::Sebas::Platform::Setup::Session.open_with_default_vault(
      config_dir / "config.yaml", data_dir, keyring: nil)
    outcome = session.commit(setup_answers_with_key("sk-default-vault"))
    session.close

    outcome.ready.should be_true
    # 不传入 vault 时，setup 自己在 <data_dir>/secrets.vault 上开库；
    # gateway 用同一个主密钥来源读到的必须是本次写入的密钥。
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
    reader.get("provider", "deepseek", "api_key").should eq("sk-default-vault")
    FileUtils.rm_rf(root)
  end

  # 会话层的基线必须取自调用方实际打开的 vault 文件（`vault.file`），
  # 不能自己拼 `data_dir/secrets.vault`：后者与真实文件不同时，守卫要么静默
  # 失效（两个 nil 相等）要么在没有任何外部写者时误报「vault 已变」。
  it "takes the session baseline from the vault's own file" do
    root = setup_scratch("baseline")
    config_dir = root / "cfg"
    data_dir = root / "data"
    Dir.mkdir_p(data_dir)
    custom = root / "vaults" / "custom.vault"
    Dir.mkdir_p(custom.parent)
    key = Random::Secure.random_bytes(32)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(custom, key)
    vault.set("provider", "openai", "api_key", "sk-elsewhere")

    session = ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault)
    session.baseline.vault_digest.should eq(Digest::SHA256.hexdigest(File.read(custom)))
    session.baseline.config_digest.should be_nil

    outcome = session.commit(setup_answers_with_key("sk-session-new"))
    session.close
    outcome.ready.should be_true
    # 没有凭空在 data_dir 下建 vault 文件
    File.exists?(data_dir / "secrets.vault").should be_false
    reader = ::Sebas::Platform::Keys::EncryptedFileVault.new(custom, key)
    reader.get("provider", "deepseek", "api_key").should eq("sk-session-new")
    FileUtils.rm_rf(root)
  end

  it "refuses to commit while an interrupted transaction is pending" do
    root = setup_scratch("pending")
    config_dir = root / "cfg"
    data_dir = root / "data"
    Dir.mkdir_p(config_dir)
    vault = setup_vault_at(data_dir)

    staging = ::Sebas::Platform::Setup::Staging.create(config_dir, "x")
    staging.write_marker(
      ::Sebas::Platform::Setup::Marker.new(txid: "x", state: "staged", pid: Process.pid,
        host: System.hostname, started_at: Time.utc.to_s,
        config_path: (config_dir / "config.yaml").to_s,
        persona_path: (config_dir / "agents/main/SOUL.md").to_s,
        persona_created: false, config_existed: false,
        original_config_file: ::Sebas::Platform::Setup::Staging::ORIGINAL_CONFIG,
        vault_keys: [] of ::Sebas::Platform::Setup::VaultKey, steps: [] of String))

    session = ::Sebas::Platform::Setup::Session.open(config_dir / "config.yaml", data_dir, vault)
    session.pending_recovery?.should be_true
    outcome = session.commit(setup_answers_with_key)
    outcome.ready.should be_false
    outcome.errors.first.should contain("Recovery")
    session.close
    File.exists?(config_dir / "config.yaml").should be_false
    FileUtils.rm_rf(root)
  end
end
