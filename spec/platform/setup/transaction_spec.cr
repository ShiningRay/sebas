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
