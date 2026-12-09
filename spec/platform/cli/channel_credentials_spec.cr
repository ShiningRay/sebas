require "spec"
require "file_utils"
require "../../../src/platform/keys/keys"
require "../../../src/platform/keys/credential_ref"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"

# 渠道凭据引用的装配面（M4x-Setup-WP4 #560）：gateway 启动前把引用解析成真值，
# 缺条目启动失败；热更新轮换后重建适配器。
private def channel_credential_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-channel-credentials", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

# 主密钥来源必须与 gateway 一致（Keys.platform_keyring）；传 nil 会得到另一把主密钥，
# 读回时表现为 "secret tampered or key mismatch"（#559 踩过同一个坑）。
private def channel_credential_vault(dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
  ::Sebas::Platform::Keys::EncryptedFileVault.open(
    dir / "secrets.vault", ::Sebas::Platform::Keys.platform_keyring)
end

# 渠道秘密只以引用出现：YAML 里没有任何密码明文。
private def channel_credential_yaml(password_ref : String) : String
  [
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        credential_refs:",
    "          user: keyring:email/test-acc/user",
    "          password: #{password_ref}",
    "agents:",
    "  main: { model: fake/chat }",
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ].join("\n")
end

private def channel_credential_gateway(dir : Path, yaml : String) : ::Sebas::Platform::CLI::Gateway
  config_path = dir / "config.yaml"
  File.write(config_path, yaml)
  config = ::Sebas::Platform::Config::Loader.from_content(yaml)
  ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, _key|
    ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
  end
end

describe "渠道凭据引用装配（M4x-Setup-WP4 #560）" do
  it "启动前把引用解析成真值，YAML 里没有秘密" do
    dir = channel_credential_dir("startup")
    vault = channel_credential_vault(dir)
    vault.set("email", "test-acc", "user", "me@example.com")
    vault.set("email", "test-acc", "password", "pw-from-vault")
    yaml = channel_credential_yaml("keyring:email/test-acc/password")
    yaml.should_not contain("pw-from-vault")

    gateway = channel_credential_gateway(dir, yaml)
    account = gateway.config.channels.email.try(&.accounts.first)
    account.should_not be_nil
    next unless account
    account.credentials["password"].should eq("pw-from-vault")
    account.credentials["user"].should eq("me@example.com")
    gateway.channels.find("email", "test-acc").should_not be_nil
    gateway.shutdown
    FileUtils.rm_rf(dir)
  end

  it "vault 缺条目时启动失败（fail-closed，不留半可用状态）" do
    dir = channel_credential_dir("missing")
    yaml = channel_credential_yaml("keyring:email/test-acc/password")
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /没有可用的条目/) do
      channel_credential_gateway(dir, yaml)
    end
    FileUtils.rm_rf(dir)
  end

  it "热更新轮换 vault 值后重建 email 适配器" do
    dir = channel_credential_dir("rotation")
    vault = channel_credential_vault(dir)
    vault.set("email", "test-acc", "user", "me@example.com")
    vault.set("email", "test-acc", "password", "pw-v1")
    yaml = channel_credential_yaml("keyring:email/test-acc/password")
    gateway = channel_credential_gateway(dir, yaml)
    before = gateway.channels.find("email", "test-acc")
    before.should_not be_nil

    # 轮换：vault 换成新值，配置树不变（引用本身没改）
    rotation_vault = channel_credential_vault(dir)
    rotation_vault.set("email", "test-acc", "password", "pw-v2")
    gateway.trigger_reload

    gateway.config.channels.email.try(&.accounts.first.credentials["password"]).should eq("pw-v2")
    after = gateway.channels.find("email", "test-acc")
    after.should_not be_nil
    after.should_not be(before)
    gateway.shutdown
    FileUtils.rm_rf(dir)
  end
end
