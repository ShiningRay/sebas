require "spec"
require "file_utils"
require "../../../src/platform/keys/hook_hmac"
require "../../../src/platform/keys/hook_secret_store"
require "../../../src/platform/keys/vault"

class HookHmacReloadingFakeVault < ::Sebas::Platform::Keys::Vault
  getter reloads = 0
  @disk = {} of String => String
  @source = {} of String => String

  def replace(channel_type : String, account_id : String, name : String, value : String) : Nil
    @source[namespaced_key(channel_type, account_id, name)] = value
  end

  def reload! : Nil
    @reloads += 1
    @disk = @source.dup
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @disk[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    @disk[namespaced_key(channel_type, account_id, name)]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @disk.delete(namespaced_key(channel_type, account_id, name))
  end
end

class HookHmacSlowSerializedVault < ::Sebas::Platform::Keys::Vault
  getter reloads = 0
  getter active = 0
  getter max_active = 0

  @guard = Mutex.new
  @entries = {"hooks/slow/secret" => "value"}

  private def enter : Nil
    @guard.synchronize do
      @active += 1
      @max_active = @active if @active > @max_active
    end
  end

  private def leave : Nil
    @guard.synchronize { @active -= 1 }
  end

  def reload! : Nil
    @reloads += 1
    enter
    sleep 5.milliseconds
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    value = @entries[namespaced_key(channel_type, account_id, name)]?
    sleep 5.milliseconds
    leave
    value
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end

private def hook_hmac_tmp_dir(tag : String) : Path
  dir = Path[Dir.tempdir, "sebas-hook-hmac-spec", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

describe "HookHmac webhook HMAC-SHA256（M12.2-WP2 #1027 E4/E5/E9）" do
  it "matches independent HMAC-SHA256 vectors over raw timestamp.body bytes" do
    ::Sebas::Platform::Keys::HookHmac.signature_for("test-secret", "1700000000", %({"a":1}))
      .should eq("sha256=8cb2c3355fca388e9ac2caec004f4d5d7045d74937ab5faad61dc11682247a9f")
    body = %({"text":"hello 世界","n": 1}\n)
    ::Sebas::Platform::Keys::HookHmac.signature_for("test-secret", "1700000000", body)
      .should eq("sha256=27c60f027aa0da1b7445b5489cf2e9dd11c435012205ef63c3a6a3a5d523af9c")
    ::Sebas::Platform::Keys::HookHmac.signature_for("test-secret", "1700000000", %({"a": 2}))
      .should eq("sha256=6fe0157728d05e52acb1bfa6d4ebf24f877b752c3d02c1a594d1def43cf2ad13")
  end

  it "verifies valid signatures, detects body/timestamp/key changes, and enforces symmetric time windows" do
    hmac = ::Sebas::Platform::Keys::HookHmac
    body = %({"text":"hello 世界","n": 1}\n)
    sig = hmac.signature_for("test-secret", "1700000000", body)
    hmac.verify("test-secret", "1700000000", sig, body, 300, 1_700_000_000_i64).ok?.should be_true
    # 过去/未来边界相等算通过，越界一步失败
    hmac.verify("test-secret", "1700000000", sig, body, 300, 1_700_000_300_i64).ok?.should be_true
    hmac.verify("test-secret", "1700000000", sig, body, 300, 1_700_000_301_i64).ok?.should be_false
    hmac.verify("test-secret", "1700000000", sig, body, 300, 1_699_999_700_i64).ok?.should be_true
    hmac.verify("test-secret", "1700000000", sig, body, 300, 1_699_999_699_i64).ok?.should be_false
    hmac.verify("test-secret", "1700000000", sig, body, 1, 1_700_000_000_i64).ok?.should be_true
    hmac.verify("test-secret", "1700000000", sig, body, 1, 1_700_000_002_i64).ok?.should be_false
    # 缺 secret / 空 secret fail-closed
    hmac.verify(nil, "1700000000", sig, body, 300, 1_700_000_000_i64).reason.should eq("secret_unavailable")
    hmac.verify("", "1700000000", sig, body, 300, 1_700_000_000_i64).reason.should eq("secret_unavailable")
    # 改 body 任一字节、改时间戳、错 secret
    hmac.verify("test-secret", "1700000000", sig, %({"text":"hello 世界","n": 2}\n), 300, 1_700_000_000_i64).reason
      .should eq("invalid_signature")
    sig2 = hmac.signature_for("test-secret", "1700000001", body)
    hmac.verify("test-secret", "1700000000", sig2, body, 300, 1_700_000_000_i64).reason.should eq("invalid_signature")
    hmac.verify("wrong-secret", "1700000000", sig, body, 300, 1_700_000_000_i64).reason.should eq("invalid_signature")
    # 时间戳文本原样入签名串（前导零不改写）
    sig_zero = hmac.signature_for("test-secret", "001700000000", body)
    hmac.verify("test-secret", "001700000000", sig_zero, body, 300, 1_700_000_000_i64).ok?.should be_true
    hmac.verify("test-secret", "1700000000", sig_zero, body, 300, 1_700_000_000_i64).reason.should eq("invalid_signature")
  end

  it "validates header grammar and timestamp format (E4/E5)" do
    hmac = ::Sebas::Platform::Keys::HookHmac
    valid_sig = "sha256=" + "0" * 64
    hmac.header_error("1700000000", valid_sig).should be_nil
    hmac.header_error("001700000000", valid_sig).should be_nil
    hmac.header_error(nil, valid_sig).should eq("invalid_timestamp")
    ["+1700000000", " 1700000000", "1700000000 ", "-1", "1.5", "abc", "", "١٢", "9" * 25].each do |bad|
      hmac.header_error(bad, valid_sig).should eq("invalid_timestamp")
    end
    hmac.header_error("1700000000", nil).should eq("invalid_signature")
    ["sha256=abc", "sha256=#{("A" * 64)}", "SHA256=#{("0" * 64)}", "#{"0" * 64}",
     "sha256=#{"0" * 63}", "sha256=#{"0" * 65}", "sha256=#{"g" * 64}", ""].each do |bad|
      hmac.header_error("1700000000", bad).should eq("invalid_signature")
    end
    ["", "+1", " 1", "1 ", "-1", "1.5", "abc", "١٢", "9" * 25].each do |bad|
      hmac.parse_timestamp(bad).should be_nil
    end
    hmac.parse_timestamp("001700000000").should eq(1_700_000_000_i64)
    hmac.parse_timestamp("1700000000").should eq(1_700_000_000_i64)
  end

  it "compares signatures in constant-time path and rejects length mismatches (E4)" do
    hmac = ::Sebas::Platform::Keys::HookHmac
    expected = "sha256=" + "a" * 64
    hmac.compare_signatures(expected, expected).should be_true
    hmac.compare_signatures(expected, "sha256=" + "a" * 63).should be_false
    hmac.compare_signatures(expected, "sha256=" + "a" * 65).should be_false
    hmac.compare_signatures(expected, "").should be_false
    hmac.compare_signatures(expected, "sha256=" + "a" * 63 + "b").should be_false
  end

  it "reads current vault secret after rotate and serializes reload+get (E8/E9)" do
    dir = hook_hmac_tmp_dir("rotate")
    begin
      path = dir / "secrets.vault"
      key = Random::Secure.random_bytes(32)
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.new(path, key)
      store = ::Sebas::Platform::Keys::HookSecretStore.new(vault)
      store.set("github", "one")
      store.current("github").should eq("one")

      # 另开一个 vault 实例模拟 CLI rotate；已有实例下一次 current 必须读到新盘面
      rotated = ::Sebas::Platform::Keys::HookSecretStore.new(
        ::Sebas::Platform::Keys::EncryptedFileVault.new(path, key))
      rotated.rotate("github", "two")
      store.current("github").should eq("two")
      store.current("absent").should be_nil
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "calls reload! before every current read and serializes concurrent reload+get" do
    vault = HookHmacReloadingFakeVault.new
    store = ::Sebas::Platform::Keys::HookSecretStore.new(vault)
    vault.replace("hooks", "github", "secret", "one")
    store.current("github").should eq("one")
    vault.reloads.should eq(1)
    vault.replace("hooks", "github", "secret", "two")
    store.current("github").should eq("two")
    vault.reloads.should eq(2)

    slow = HookHmacSlowSerializedVault.new
    slow_store = ::Sebas::Platform::Keys::HookSecretStore.new(slow)
    done = Channel(Nil).new(4)
    4.times do
      spawn do
        slow_store.current("slow").should eq("value")
        done.send(nil)
      end
    end
    4.times { done.receive }
    slow.reloads.should eq(4)
    slow.active.should eq(0)
    slow.max_active.should eq(1)
  end
end
