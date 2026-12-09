require "spec"
require "file_utils"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"

# 渠道账号秘密的提交与回滚（M4x-Setup-WP4，#560 §5.8）：
# - 秘密只写 vault，配置只留 `keyring:` 引用；
# - 后续阶段失败时 compare-and-restore 回滚到旧值/删除；
# - 提交后从正式路径回读一致。
private record SetupChannelEnv,
  root : Path,
  config_path : Path,
  data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault

private def setup_channel_env(name : String) : SetupChannelEnv
  root = Path[Dir.tempdir, "sebas-setup-channel", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  config_path = root / "cfg" / "config.yaml"
  data_dir = root / "data"
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
  SetupChannelEnv.new(root, config_path, data_dir, vault)
end

private def setup_channel_answers(secret : String? = "imap-secret") : ::Sebas::Platform::Setup::Answers
  account = ::Sebas::Platform::Setup::ChannelAccount.new("email", "ops",
    {"platform" => "imap.example.com", "receive" => "imap-idle"})
    .with_credential("user", "ops@example.com")
  account = account.with_credential("password", secret) if secret
  ::Sebas::Platform::Setup::Answers.new(
    provider_id: "deepseek", model: "deepseek-chat", channels: [account])
    .with_credential("sk-provider")
end

private def setup_channel_transaction(env : SetupChannelEnv,
                                      hooks : ::Sebas::Platform::Setup::Transaction::Hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new)
  ::Sebas::Platform::Setup::Transaction.open(env.config_path, env.data_dir, env.vault, hooks: hooks)
end

describe "channel credential transaction" do
  it "写入 vault、配置只留引用，并从正式路径回读" do
    env = setup_channel_env("happy")
    begin
      outcome = setup_channel_transaction(env).commit(setup_channel_answers)
      outcome.ready.should be_true
      yaml = File.read(env.config_path)
      yaml.should contain("keyring:email/ops/password")
      yaml.should_not contain("imap-secret")
      env.vault.reload!
      env.vault.get("email", "ops", "password").should eq("imap-secret")
      outcome.verified.any?(&.includes?("email/ops/password reads back")).should be_true
      outcome.steps.should contain("vault_written")
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "后续阶段失败时删除本次新建的 vault 条目" do
    env = setup_channel_env("rollback")
    begin
      boom = ->(_step : String) { raise "boom after vault write" }
      hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(at: boom)
      outcome = setup_channel_transaction(env, hooks).commit(setup_channel_answers)
      outcome.ready.should be_false
      env.vault.reload!
      env.vault.get("email", "ops", "password").should be_nil
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "旧值存在时 compare-and-restore 回滚到旧值" do
    env = setup_channel_env("restore")
    begin
      env.vault.set("email", "ops", "password", "old-secret")
      boom = ->(_step : String) { raise "boom after vault write" }
      hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(at: boom)
      outcome = setup_channel_transaction(env, hooks).commit(setup_channel_answers("new-secret"))
      outcome.ready.should be_false
      env.vault.reload!
      env.vault.get("email", "ops", "password").should eq("old-secret")
    ensure
      FileUtils.rm_rf(env.root)
    end
  end
end
