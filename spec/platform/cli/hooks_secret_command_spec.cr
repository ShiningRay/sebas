require "spec"
require "file_utils"
require "../../../src/platform/cli/hooks_command"
require "../../../src/platform/keys/hook_secret_store"
require "../../../src/platform/keys/vault"
require "../../../src/platform/cli/cli"

# 测试用内存 vault（实现 Vault 抽象；不触碰 keyring/磁盘）。
class HooksSecretSpecVault < ::Sebas::Platform::Keys::Vault
  getter entries = {} of String => String

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @entries[namespaced_key(channel_type, account_id, name)]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end

private def hooks_secret_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-hooks-secret-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def hooks_secret_run(args : Array(String), vault : ::Sebas::Platform::Keys::Vault,
                             stdin_text : String = "", dir : Path? = nil)
  data_dir = dir || hooks_secret_dir("run")
  input = IO::Memory.new(stdin_text)
  output = IO::Memory.new
  error = IO::Memory.new
  status = ::Sebas::Platform::CLI::HooksSecretCommand.run(
    args, data_dir, vault, input, output, error
  )
  {status: status, stdout: output.to_s, stderr: error.to_s}
end

describe "HookSecretStore 与 sebas hooks secret（M12.2-WP1 #1026 E3/E14）" do
  it "uses the flat vault namespace hooks/<name>/secret and supports get/set/delete/rotate" do
    vault = HooksSecretSpecVault.new
    store = ::Sebas::Platform::Keys::HookSecretStore.new(vault)

    ::Sebas::Platform::Keys::HookSecretStore.key_for("github").should eq("hooks/github/secret")
    store.key("github").should eq("hooks/github/secret")
    store.key("team/hook").should eq("hooks/team/hook/secret")
    store.exists?("github").should be_false
    store.get("github").should be_nil

    store.set("github", "one")
    store.get("github").should eq("one")
    store.exists?("github").should be_true
    vault.entries.keys.should eq(["hooks/github/secret"])

    store.set("team/hook", "slash")
    store.get("team/hook").should eq("slash")
    vault.entries.has_key?("hooks/team/hook/secret").should be_true

    store.rotate("github", "two")
    store.get("github").should eq("two")
    vault.entries["hooks/github/secret"].should eq("two")
    vault.entries.size.should eq(2)
    vault.entries.values.should_not contain("one")

    store.delete("github")
    store.get("github").should be_nil
    store.exists?("github").should be_false
    store.delete("github") # 幂等

    expect_raises(::Sebas::Platform::Keys::VaultError) do
      store.rotate("missing", "new")
    end
    store.get("missing").should be_nil
    ["", "   ", "bad\nname", "bad\u0000name"].each do |bad|
      expect_raises(::Sebas::Platform::Keys::VaultError) { store.set(bad, "val") }
      expect_raises(::Sebas::Platform::Keys::VaultError) { store.get(bad) }
    end
    ["", "   "].each do |bad_secret|
      expect_raises(::Sebas::Platform::Keys::VaultError) { store.set("team/hook", bad_secret) }
      expect_raises(::Sebas::Platform::Keys::VaultError) { store.rotate("team/hook", bad_secret) }
    end
    store.get("team/hook").should eq("slash")
  end

  it "persists encrypted in EncryptedFileVault, round-trips after reopen, and hides plaintext" do
    dir = hooks_secret_dir("encrypted")
    begin
      path = dir / "secrets.vault"
      key = Random::Secure.random_bytes(32)
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(path, key)
      store = ::Sebas::Platform::Keys::HookSecretStore.new(vault)
      secret = "hook-plaintext-never-on-disk-#{Random::Secure.hex(6)}"
      store.set("github", secret)
      store.set("team/ops", "second-secret")

      raw_text = File.read(path)
      raw_text.should_not contain(secret)
      raw_text.should_not contain("second-secret")
      parsed = JSON.parse(raw_text)
      parsed["entries"].as_h.has_key?("hooks/github/secret").should be_true
      parsed["entries"].as_h.has_key?("hooks/team/ops/secret").should be_true

      reopened = ::Sebas::Platform::Keys::HookSecretStore.new(
        ::Sebas::Platform::Keys::EncryptedFileVault.new(path, key)
      )
      reopened.get("github").should eq(secret)
      reopened.get("team/ops").should eq("second-secret")
      reopened.rotate("github", "rotated-secret")
      File.read(path).should_not contain("rotated-secret")
      reopened.get("github").should eq("rotated-secret")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "set reads one line from stdin, rejects existing/empty/stdin-less, never echoes secret" do
    vault = HooksSecretSpecVault.new
    dir = hooks_secret_dir("cli-set")
    begin
      secret = "set-secret-#{Random::Secure.hex(6)}"
      result = hooks_secret_run(["set", "github"], vault, "  #{secret}  \n", dir)
      result[:status].should eq(0)
      result[:stdout].should contain("ok: hooks secret set github")
      result[:stdout].should_not contain(secret)
      result[:stderr].should_not contain(secret)
      vault.get("hooks", "github", "secret").should eq(secret)

      second = "second-secret-#{Random::Secure.hex(6)}"
      dup = hooks_secret_run(["set", "github"], vault, "#{second}\n", dir)
      dup[:status].should eq(1)
      dup[:stderr].should contain("rotate")
      dup[:stdout].should_not contain(secret)
      dup[:stderr].should_not contain(secret)
      dup[:stdout].should_not contain(second)
      dup[:stderr].should_not contain(second)
      vault.get("hooks", "github", "secret").should eq(secret)

      empty = hooks_secret_run(["set", "empty-hook"], vault, "\n", dir)
      empty[:status].should eq(1)
      vault.get("hooks", "empty-hook", "secret").should be_nil
      blank = hooks_secret_run(["set", "blank-hook"], vault, "   \n", dir)
      blank[:status].should eq(1)
      vault.get("hooks", "blank-hook", "secret").should be_nil
      eof = hooks_secret_run(["set", "eof-hook"], vault, "", dir)
      eof[:status].should eq(1)
      vault.get("hooks", "eof-hook", "secret").should be_nil

      argv_secret = "must-not-be-argv-secret-#{Random::Secure.hex(4)}"
      extra = hooks_secret_run(["set", "argv-hook", argv_secret], vault, "", dir)
      extra[:status].should eq(1)
      extra[:stdout].should_not contain(argv_secret)
      extra[:stderr].should_not contain(argv_secret)
      vault.get("hooks", "argv-hook", "secret").should be_nil

      missing = hooks_secret_run(["set"], vault, "#{secret}\n", dir)
      missing[:status].should eq(1)
      missing[:stdout].should_not contain(secret)
      missing[:stderr].should_not contain(secret)
      unknown = hooks_secret_run(["status", "github"], vault, "", dir)
      unknown[:status].should eq(1)
      unknown[:stderr].should contain("未知 hooks secret 子命令")
      help = hooks_secret_run(["--help"], vault, "", dir)
      help[:status].should eq(0)
      help[:stdout].should contain("hooks secret")
      help[:stdout].should_not contain("status")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "rotate requires existing entry, overwrites immediately with no grace copy, and rejects empty input" do
    vault = HooksSecretSpecVault.new
    dir = hooks_secret_dir("cli-rotate")
    begin
      old_secret = "old-rotate-secret-#{Random::Secure.hex(6)}"
      new_secret = "new-rotate-secret-#{Random::Secure.hex(6)}"
      vault.set("hooks", "github", "secret", old_secret)

      missing_secret = "never-stored-rotate-secret-#{Random::Secure.hex(6)}"
      missing = hooks_secret_run(["rotate", "missing"], vault, "#{missing_secret}\n", dir)
      missing[:status].should eq(1)
      missing[:stderr].should contain("not found")
      missing[:stdout].should_not contain(missing_secret)
      missing[:stderr].should_not contain(missing_secret)
      vault.get("hooks", "missing", "secret").should be_nil

      rotated = hooks_secret_run(["rotate", "github"], vault, "  #{new_secret}  \n", dir)
      rotated[:status].should eq(0)
      rotated[:stdout].should contain("ok: hooks secret rotate github")
      rotated[:stdout].should_not contain(old_secret)
      rotated[:stdout].should_not contain(new_secret)
      rotated[:stderr].should_not contain(old_secret)
      rotated[:stderr].should_not contain(new_secret)
      vault.get("hooks", "github", "secret").should eq(new_secret)
      vault.entries.keys.should eq(["hooks/github/secret"])
      vault.entries.values.should_not contain(old_secret)

      empty = hooks_secret_run(["rotate", "github"], vault, "   \n", dir)
      empty[:status].should eq(1)
      vault.get("hooks", "github", "secret").should eq(new_secret)
      empty[:stdout].should_not contain(new_secret)
      empty[:stderr].should_not contain(new_secret)

      no_name = hooks_secret_run(["rotate"], vault, "#{new_secret}\n", dir)
      no_name[:status].should eq(1)
      vault.get("hooks", "github", "secret").should eq(new_secret)
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "delete is idempotent and reports action/name only" do
    vault = HooksSecretSpecVault.new
    dir = hooks_secret_dir("cli-delete")
    begin
      secret = "delete-secret-#{Random::Secure.hex(6)}"
      vault.set("hooks", "github", "secret", secret)
      deleted = hooks_secret_run(["delete", "github"], vault, "", dir)
      deleted[:status].should eq(0)
      deleted[:stdout].should contain("ok: hooks secret delete github")
      deleted[:stdout].should_not contain(secret)
      deleted[:stderr].should_not contain(secret)
      vault.get("hooks", "github", "secret").should be_nil

      again = hooks_secret_run(["delete", "github"], vault, "", dir)
      again[:status].should eq(0)
      again[:stdout].should contain("ok: hooks secret delete github")
      missing = hooks_secret_run(["delete", "never-there"], vault, "", dir)
      missing[:status].should eq(0)
      missing[:stdout].should contain("ok: hooks secret delete never-there")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "HooksCommand routes secret and rejects unknown subcommands" do
    vault = HooksSecretSpecVault.new
    dir = hooks_secret_dir("group")
    begin
      secret = "group-secret"
      input = IO::Memory.new("#{secret}\n")
      output = IO::Memory.new
      error = IO::Memory.new
      status = ::Sebas::Platform::CLI::HooksCommand.run(
        ["secret", "set", "github"], dir, vault, input, output, error
      )
      status.should eq(0)
      vault.get("hooks", "github", "secret").should eq(secret)
      output.to_s.should_not contain(secret)
      error.to_s.should_not contain(secret)

      bad_out = IO::Memory.new
      bad_err = IO::Memory.new
      ::Sebas::Platform::CLI::HooksCommand.run(
        ["nope"], dir, vault, IO::Memory.new, bad_out, bad_err
      ).should eq(1)
      bad_err.to_s.should contain("未知 hooks 子命令")

      help_out = IO::Memory.new
      ::Sebas::Platform::CLI::HooksCommand.run(
        ["help"], dir, vault, IO::Memory.new, help_out, IO::Memory.new
      ).should eq(0)
      help_out.to_s.should contain("hooks secret")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "CLI.run exposes hooks help and rejects argv secret without opening vault or echoing it" do
    dir = hooks_secret_dir("cli-run")
    previous_home = ENV["SEBAS_HOME"]?
    ENV["SEBAS_HOME"] = dir.to_s
    begin
      help_out = IO::Memory.new
      help_err = IO::Memory.new
      ::Sebas::Platform::CLI.run(["hooks"], stdin: IO::Memory.new,
        stdout: help_out, stderr: help_err).should eq(0)
      help_out.to_s.should contain("hooks secret")
      help_err.to_s.should be_empty

      bad_out = IO::Memory.new
      bad_err = IO::Memory.new
      leaked = "argv-secret-must-not-appear-#{Random::Secure.hex(5)}"
      ::Sebas::Platform::CLI.run(["hooks", "secret", "set", "github", leaked],
        stdin: IO::Memory.new, stdout: bad_out, stderr: bad_err).should eq(1)
      bad_out.to_s.should_not contain(leaked)
      bad_err.to_s.should_not contain(leaked)
      File.exists?(dir / "data" / "secrets.vault").should be_false

      status_out = IO::Memory.new
      status_err = IO::Memory.new
      ::Sebas::Platform::CLI.run(["hooks", "secret", "status", "github"],
        stdin: IO::Memory.new, stdout: status_out, stderr: status_err).should eq(1)
      status_err.to_s.should contain("未知 hooks secret 子命令")
    ensure
      if previous_home
        ENV["SEBAS_HOME"] = previous_home
      else
        ENV.delete("SEBAS_HOME")
      end
      FileUtils.rm_rf(dir)
    end
  end
end
