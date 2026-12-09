require "spec"
require "file_utils"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/keys/credential_ref"

# 渠道凭据引用（M4x-Setup-WP4 #560）：解析、账号上下文校验与合并取值的纯单元面。
private def credential_ref_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-credential-ref", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def credential_ref_vault(dir : Path) : ::Sebas::Platform::Keys::EncryptedFileVault
  ::Sebas::Platform::Keys::EncryptedFileVault.open(dir / "secrets.vault", nil)
end

describe "渠道凭据引用（M4x-Setup-WP4 #560）" do
  it "解析 keyring:<channel>/<account>/<name> 并可原样写回" do
    ref = ::Sebas::Platform::Keys::CredentialRef.parse("keyring:email/main/password")
    ref.channel_type.should eq("email")
    ref.account_id.should eq("main")
    ref.name.should eq("password")
    ref.to_s.should eq("keyring:email/main/password")
  end

  it "拒绝缺前缀、段数不对与空段的引用" do
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /必须以 keyring: 开头/) do
      ::Sebas::Platform::Keys::CredentialRef.parse("vault:email/main/password")
    end
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /形如 keyring/) do
      ::Sebas::Platform::Keys::CredentialRef.parse("keyring:email/main")
    end
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /不能为空/) do
      ::Sebas::Platform::Keys::CredentialRef.parse("keyring:email//password")
    end
  end

  it "按账号上下文校验：指向别的渠道或账号即错" do
    ref = ::Sebas::Platform::Keys::CredentialRef.parse("keyring:email/main/password")
    ref.check!("email", "main", "channels.email.accounts[0]").should eq(ref)
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /指向渠道 'email'，但账号属于 'wecom'/) do
      ref.check!("wecom", "main", "label")
    end
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /指向账号 'main'，但账号 id 是 'other'/) do
      ref.check!("email", "other", "label")
    end
  end

  it "merge! 从 vault 取值并覆盖同名明文" do
    dir = credential_ref_dir("merge")
    vault = credential_ref_vault(dir)
    vault.set("email", "main", "password", "pw-from-vault")
    credentials = {"password" => "plain-ignored", "user" => "me@example.com"}
    ::Sebas::Platform::Keys::CredentialRef.merge!(credentials,
      {"password" => "keyring:email/main/password"}, "email", "main", "label", vault)
    credentials["password"].should eq("pw-from-vault")
    credentials["user"].should eq("me@example.com")
    FileUtils.rm_rf(dir)
  end

  it "merge! 在条目缺失、空值或无 vault 时 fail-closed" do
    dir = credential_ref_dir("missing")
    vault = credential_ref_vault(dir)
    credentials = {} of String => String
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /没有可用的条目/) do
      ::Sebas::Platform::Keys::CredentialRef.merge!(credentials,
        {"password" => "keyring:email/main/password"}, "email", "main", "label", vault)
    end
    vault.set("email", "main", "password", "   ")
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /没有可用的条目/) do
      ::Sebas::Platform::Keys::CredentialRef.merge!(credentials,
        {"password" => "keyring:email/main/password"}, "email", "main", "label", vault)
    end
    expect_raises(::Sebas::Platform::Keys::CredentialRefError, /需要 vault/) do
      ::Sebas::Platform::Keys::CredentialRef.merge!(credentials,
        {"password" => "keyring:email/main/password"}, "email", "main", "label", nil)
    end
    FileUtils.rm_rf(dir)
  end

  it "refs 为空是常态（明文配置仍合法），不做任何改动" do
    credentials = {"user" => "me@example.com"}
    ::Sebas::Platform::Keys::CredentialRef.merge!(credentials,
      {} of String => String, "email", "main", "label", nil)
    credentials.should eq({"user" => "me@example.com"})
  end
end
