require "spec"
require "file_utils"
require "digest/sha256"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/recovery"

# 崩溃恢复：恢复上次状态 / 放弃草稿 / vault 已写入时拒绝假回滚
# （M4x-Setup-WP1，#557；proposal §5.4/§5.5）。
private record SetupRecoveryEnv,
  root : Path,
  config_dir : Path,
  config_path : Path,
  data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault,
  persona_path : Path,
  original : String,
  published : String

SETUP_RECOVERY_ORIGINAL = <<-YAML
  agents:
    other:
      provider: openai
      model: gpt-4o
  YAML

SETUP_RECOVERY_PUBLISHED = <<-YAML
  agents:
    main:
      provider: deepseek
      model: deepseek-chat
  YAML

# 造一个「提交中途崩溃」的现场：暂存区 + 提交标记 + （默认）已发布的配置。
private def setup_recovery_scenario(name : String,
                                    config_existed : Bool = true,
                                    persona_created : Bool = false,
                                    vault_keys : Array(::Sebas::Platform::Setup::VaultKey) = [] of ::Sebas::Platform::Setup::VaultKey,
                                    state : String = "config_published",
                                    steps : Array(String) = ["staged", "config_published"],
                                    rename_happened : Bool = true) : SetupRecoveryEnv
  root = Path[Dir.tempdir, "sebas-setup-recovery", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  config_dir = root / "cfg"
  config_path = config_dir / "config.yaml"
  data_dir = root / "data"
  Dir.mkdir_p(config_dir)
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)

  File.write(config_path, SETUP_RECOVERY_ORIGINAL) if config_existed
  staging = ::Sebas::Platform::Setup::Staging.create(config_dir, "tx")
  staging.write(::Sebas::Platform::Setup::Staging::STAGED_CONFIG, SETUP_RECOVERY_PUBLISHED)
  staging.write(::Sebas::Platform::Setup::Staging::ORIGINAL_CONFIG, SETUP_RECOVERY_ORIGINAL)
  persona_path = config_dir / "agents" / "main" / "SOUL.md"
  if persona_created
    staging.write(::Sebas::Platform::Setup::Staging::STAGED_PERSONA, "staged persona")
    Dir.mkdir_p(persona_path.parent)
    File.write(persona_path, "staged persona")
  end

  # 崩溃发生在「配置已发布」之后：正式文件此刻就是暂存内容。
  # rename_happened=false 模拟镜像窗口：标记已推进到 publishing，但 rename 还没发生。
  File.write(config_path, SETUP_RECOVERY_PUBLISHED) if rename_happened
  staging.write_marker(
    ::Sebas::Platform::Setup::Marker.new(txid: "tx", state: state,
      pid: 999_999_i64, host: System.hostname, started_at: Time.utc.to_s,
      config_path: config_path.to_s, persona_path: persona_path.to_s,
      persona_created: persona_created, config_existed: config_existed,
      original_config_file: ::Sebas::Platform::Setup::Staging::ORIGINAL_CONFIG,
      vault_keys: vault_keys, steps: steps))
  SetupRecoveryEnv.new(root, config_dir, config_path, data_dir, vault, persona_path,
    SETUP_RECOVERY_ORIGINAL, SETUP_RECOVERY_PUBLISHED)
end

describe "setup recovery (M4x-Setup-WP1 #557)" do
  it "restores the pre-crash config bytes and clears the staging area" do
    env = setup_recovery_scenario("restore")
    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)

    outcome.ok?.should be_true
    outcome.marker_cleared.should be_true
    File.read(env.config_path).should eq(SETUP_RECOVERY_ORIGINAL)
    Dir.exists?(env.config_dir / ".sebas-setup").should be_false
    FileUtils.rm_rf(env.root)
  end

  it "removes the config the interrupted run created" do
    env = setup_recovery_scenario("created", config_existed: false)
    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)

    outcome.ok?.should be_true
    File.exists?(env.config_path).should be_false
    FileUtils.rm_rf(env.root)
  end

  it "removes the persona the interrupted run created" do
    env = setup_recovery_scenario("persona", persona_created: true)
    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)

    outcome.ok?.should be_true
    File.exists?(env.persona_path).should be_false
    Dir.exists?(env.config_dir / "agents").should be_false
    FileUtils.rm_rf(env.root)
  end

  it "refuses to fake a rollback when the vault already holds the new secret" do
    digest = Digest::SHA256.hexdigest("sk-written-just-before-crash")
    key = ::Sebas::Platform::Setup::VaultKey.new("provider", "deepseek", "api_key", false, digest)
    env = setup_recovery_scenario("vault", vault_keys: [key])
    env.vault.set("provider", "deepseek", "api_key", "sk-written-just-before-crash")

    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)
    outcome.blocked.should be_true
    outcome.marker_cleared.should be_false
    outcome.kept.any?(&.includes?("never persisted")).should be_true
    # 配置保持「已发布」状态，不制造「旧配置 + 新密钥」的静默错配
    File.read(env.config_path).should eq(SETUP_RECOVERY_PUBLISHED)
    Dir.exists?(env.config_dir / ".sebas-setup").should be_true
    FileUtils.rm_rf(env.root)
  end

  it "reports an unreadable marker instead of guessing" do
    env = setup_recovery_scenario("corrupt")
    marker_path = env.config_dir / ".sebas-setup" / "commit.json"
    File.write(marker_path, "{not json")

    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)
    outcome.ok?.should be_false
    outcome.residuals.first.should contain("unreadable")
    File.read(env.config_path).should eq(SETUP_RECOVERY_PUBLISHED)
    FileUtils.rm_rf(env.root)
  end

  it "abandons the draft without touching published files" do
    env = setup_recovery_scenario("abandon")
    outcome = ::Sebas::Platform::Setup::Recovery.abandon(env.config_dir, env.data_dir)

    outcome.marker_cleared.should be_true
    Dir.exists?(env.config_dir / ".sebas-setup").should be_false
    File.read(env.config_path).should eq(SETUP_RECOVERY_PUBLISHED)
    FileUtils.rm_rf(env.root)
  end

  it "takes over a stale lock left behind by the crashed run" do
    env = setup_recovery_scenario("lock")
    lock_dir = env.data_dir / ".setup-lock"
    Dir.mkdir_p(lock_dir)
    File.write(lock_dir / "owner.json",
      ::Sebas::Platform::Setup::Owner.new(999_999_i64, System.hostname, Time.utc.to_s,
        env.data_dir.to_s).to_json)

    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)
    outcome.ok?.should be_true
    File.read(env.config_path).should eq(SETUP_RECOVERY_ORIGINAL)
    Dir.exists?(lock_dir).should be_false
    FileUtils.rm_rf(env.root)
  end

  # 关键回归：崩溃可能发生在「vault 已写入、标记刚写到 vault 意图」的窗口。
  # 此时恢复流程若只看 marker.state 不看 marker.vault_keys，就会把配置回滚成
  # 旧字节，留下「旧配置 + 新密钥」的静默错配。
  it "blocks the rollback when the marker carries a vault intent even before verify" do
    digest = Digest::SHA256.hexdigest("sk-written-then-crash")
    key = ::Sebas::Platform::Setup::VaultKey.new("provider", "deepseek", "api_key", false, digest)
    env = setup_recovery_scenario("vault-intent", vault_keys: [key],
      state: "vault_written", steps: ["staged", "persona_published", "config_published", "vault_written"])
    env.vault.set("provider", "deepseek", "api_key", "sk-written-then-crash")

    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)
    outcome.blocked.should be_true
    outcome.marker_cleared.should be_false
    File.read(env.config_path).should eq(SETUP_RECOVERY_PUBLISHED)
    FileUtils.rm_rf(env.root)
  end

  # 标记里有 vault 意图但值其实没落盘（崩在 set 之前）：可以安全回滚配置。
  it "restores the config when the recorded vault write never landed" do
    digest = Digest::SHA256.hexdigest("sk-never-written")
    key = ::Sebas::Platform::Setup::VaultKey.new("provider", "deepseek", "api_key", false, digest)
    env = setup_recovery_scenario("vault-intent-empty", vault_keys: [key],
      state: "vault_written", steps: ["staged", "config_published", "vault_written"])

    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)
    outcome.blocked.should be_false
    outcome.marker_cleared.should be_true
    File.read(env.config_path).should eq(SETUP_RECOVERY_ORIGINAL)
    FileUtils.rm_rf(env.root)
  end

  # 镜像窗口：标记停在 `config_publishing`、rename 其实已经发生。旧实现只看
  # `config_published`，会把新配置留在盘上并报「无事可做」。
  it "rolls back a config whose marker stopped at the publishing intent" do
    env = setup_recovery_scenario("mirror-published",
      state: "config_publishing", steps: ["staged", "config_publishing"])
    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)

    outcome.ok?.should be_true
    File.read(env.config_path).should eq(SETUP_RECOVERY_ORIGINAL)
    FileUtils.rm_rf(env.root)
  end

  # 同一个意图态，但 rename 没发生：磁盘还是原文，恢复流程必须说清「无事可做」
  # 而不是把它当成「被别人改过」。
  it "reports nothing to roll back when the publishing intent never renamed" do
    env = setup_recovery_scenario("mirror-not-published", rename_happened: false,
      state: "config_publishing", steps: ["staged", "config_publishing"])
    outcome = ::Sebas::Platform::Setup::Recovery.restore(env.config_dir, env.data_dir, env.vault)

    outcome.ok?.should be_true
    outcome.kept.any?(&.includes?("still holds its pre-crash bytes")).should be_true
    File.read(env.config_path).should eq(SETUP_RECOVERY_ORIGINAL)
    FileUtils.rm_rf(env.root)
  end

  it "is a no-op when nothing is pending" do
    root = Path[Dir.tempdir, "sebas-setup-recovery", "idle-#{Random::Secure.hex(4)}"]
    config_dir = root / "cfg"
    Dir.mkdir_p(config_dir)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "data" / "secrets.vault", nil)

    outcome = ::Sebas::Platform::Setup::Recovery.restore(config_dir, root / "data", vault)
    outcome.marker_cleared.should be_false
    outcome.restored.should be_empty
    FileUtils.rm_rf(root)
  end
end
