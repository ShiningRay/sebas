require "spec"
require "file_utils"
require "../../../src/platform/keys/vault"

# vault 落盘原子性与权限（M4x-Setup-WP1 #557 的凭据事务前提）。
#
# 整份 vault 每次写入都被全量重写：直接 `File.write` 期间崩溃会留下半截 JSON，
# 让**所有**凭据一起解不开。这里锁定两条可观察事实：
#   1. 写入走同目录 temp + rename，成功/失败都不留 temp 残留；
#   2. 主文件始终是完整可解析的 JSON，陈旧 temp 不影响重开。
private def vault_atomic_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-vault-atomic", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

describe "encrypted vault persistence (#557)" do
  it "leaves no temp files behind and keeps the payload parseable" do
    dir = vault_atomic_dir("persist")
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", Random::Secure.random_bytes(32))
    vault.set("provider", "deepseek", "api_key", "sk-one")
    vault.set("provider", "openai", "api_key", "sk-two")
    vault.delete("provider", "openai", "api_key")

    leftovers = Dir.children(dir).select(&.includes?(".tmp."))
    leftovers.should be_empty
    payload = JSON.parse(File.read(dir / "secrets.vault"))
    payload["v"].as_i.should eq(1)
    payload["entries"].as_h.keys.should eq(["provider/deepseek/api_key"])
    FileUtils.rm_rf(dir)
  end

  it "ignores a stale temp file left by a crashed write" do
    dir = vault_atomic_dir("stale")
    key = Random::Secure.random_bytes(32)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", key)
    vault.set("provider", "deepseek", "api_key", "sk-kept")

    # 模拟崩在 rename 之前：半截 temp 留在同目录
    File.write(dir / ".secrets.vault.tmp.9999.dead", %({"v":1,"entries":{"provider/deepseek/api_key":))

    reopened = ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", key)
    reopened.get("provider", "deepseek", "api_key").should eq("sk-kept")
    FileUtils.rm_rf(dir)
  end

  it "replaces the previous payload atomically (readers never see a truncated file)" do
    dir = vault_atomic_dir("replace")
    key = Random::Secure.random_bytes(32)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", key)
    vault.set("provider", "deepseek", "api_key", "sk-first")
    before = File.read(dir / "secrets.vault")

    vault.set("provider", "deepseek", "api_key", "sk-second")
    after = File.read(dir / "secrets.vault")
    after.should_not eq(before)
    # 旧密文不会被“就地截断”：两份快照都是完整文档
    JSON.parse(before)["entries"].as_h.size.should eq(1)
    JSON.parse(after)["entries"].as_h.size.should eq(1)

    reopened = ::Sebas::Platform::Keys::EncryptedFileVault.new(dir / "secrets.vault", key)
    reopened.get("provider", "deepseek", "api_key").should eq("sk-second")
    FileUtils.rm_rf(dir)
  end

  {% unless flag?(:windows) %}
    it "writes the vault with 0600 permissions" do
      dir = vault_atomic_dir("perm")
      path = dir / "secrets.vault"
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(path, Random::Secure.random_bytes(32))
      vault.set("provider", "deepseek", "api_key", "sk-perm")

      info = File.info(path)
      (info.permissions.value & 0o777).should eq(0o600)
      FileUtils.rm_rf(dir)
    end

    # 反证用：就地 `File.write` 会沿用同一个 inode；temp + rename 必然换掉它。
    # 这条断言在「旧的直接写」实现下会失败，因此它是本次原子化修复的真凭据。
    it "replaces the file through rename, not in-place truncation" do
      dir = vault_atomic_dir("inode")
      path = dir / "secrets.vault"
      key = Random::Secure.random_bytes(32)
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(path, key)
      vault.set("provider", "deepseek", "api_key", "sk-first")
      inode = File.info(path)

      vault.set("provider", "deepseek", "api_key", "sk-second")
      after = File.info(path)
      after.inode.should_not eq(inode.inode)
      FileUtils.rm_rf(dir)
    end
  {% end %}
end
