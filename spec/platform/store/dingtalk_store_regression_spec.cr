# spec-external-ok: 钉钉 inbox 仓储清理失败保持 / 脱敏 fail-closed 回归断言，
# 纯 SQLite + 可控失败 vault 替身，零网络、零真实凭据（#888）。
require "spec"
require "json"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/platform/store/dingtalk_store"
require "../../../src/platform/keys/vault"
require "../../../src/platform/keys/win_credential_manager"

alias RegStoreNS = Sebas::Platform::Store
alias RegStore = RegStoreNS::DingtalkStore

# 真实的 AES-GCM 文件库，仅 delete 可按开关失败，用于验证清理 fail-closed 与重试。
class RegFailDeleteVault < Sebas::Platform::Keys::EncryptedFileVault
  getter delete_attempts = 0
  property? fail_deletes : Bool = true

  def initialize(file : String | Path)
    super(file, Random::Secure.random_bytes(32))
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @delete_attempts += 1
    raise Sebas::Platform::Keys::VaultError.new("simulated vault delete failure") if @fail_deletes
    super
  end
end

private def reg_env(tag : String)
  root = Path[Dir.tempdir, "sebas-dt-store-regression", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  dt = RegStore.new(store.db)
  dt.ensure_runtime_schema
  {root, store, vault, dt}
end

private def reg_raw(msg_id : String = "m1", content : String = "hello",
                    webhook : String? = nil) : String
  data = {
    "msgId"            => JSON::Any.new(msg_id),
    "msgtype"          => JSON::Any.new("text"),
    "conversationType" => JSON::Any.new(1),
    "conversationId"   => JSON::Any.new("conv-1"),
    "senderStaffId"    => JSON::Any.new("staff-1"),
    "text"             => JSON::Any.new({"content" => JSON::Any.new(content)}),
  } of String => JSON::Any
  data["sessionWebhook"] = JSON::Any.new(webhook) if webhook
  JSON::Any.new(data).to_json
end

private def reg_entry(event_id : String = "dingtalk:main:m1", msg_id : String = "m1",
                      content : String = "hello", raw : String? = nil,
                      webhook : String? = nil, expiry : Int64? = nil,
                      account_id : String = "main") : RegStoreNS::DingtalkIncoming
  raw_json = raw || reg_raw(msg_id, content, webhook)
  RegStoreNS::DingtalkIncoming.new(
    account_id: account_id, event_id: event_id, msg_id: msg_id,
    peer: "c2c:staff-1", chat_type: "p2p", conversation_id: "conv-1",
    conversation_type: 1, sender_staff_id: "staff-1", sender_corp_id: nil,
    sender_nick: nil, robot_code: nil, content: content, raw: raw_json,
    session_webhook: webhook, session_webhook_expired_time: expiry)
end

private def reg_db_int(db : ::DB::Database, sql : String, *args) : Int64
  value = 0_i64
  db.query(sql, *args) do |result_set|
    result_set.each { value = result_set.read(Int64) }
  end
  value
end

describe RegStore do
  it "F3: retention_sweep keeps rows and webhook markers when vault delete fails, then retries" do
    root, store, _vault, dt = reg_env("retention-fail")
    vault = RegFailDeleteVault.new(root / "fail.vault")
    now = ::Time.utc
    now_ms = now.to_unix_ms
    old_ms = now_ms - 8_i64 * 24 * 3600 * 1000
    expired = reg_entry(event_id: "dingtalk:main:expired", msg_id: "expired", content: "expired",
      webhook: "hook-expired", expiry: now_ms - 1000)
    old = reg_entry(event_id: "dingtalk:main:old", msg_id: "old", content: "old",
      webhook: "hook-old", expiry: now_ms + 3_600_000)
    dt.incoming_save(expired, vault).should be_true
    dt.incoming_save(old, vault).should be_true
    store.db.exec("UPDATE dingtalk_inbox SET created_at_ms = ? WHERE event_id = ?", old_ms, old.event_id)

    # 第一轮两个 delete 均失败：过期 webhook 的 marker 与 >7 天行都保留。
    deleted, cleared = dt.retention_sweep(now, vault)
    deleted.should eq(0)
    cleared.should eq(0)
    vault.delete_attempts.should eq(2)
    dt.incoming_exists?(expired.event_id).should be_true
    dt.incoming_exists?(old.event_id).should be_true
    reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", expired.event_id).should eq(1)
    reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", old.event_id).should eq(1)
    vault.get("dingtalk", "main", RegStore.webhook_key(expired.event_id)).should eq("hook-expired")
    vault.get("dingtalk", "main", RegStore.webhook_key(old.event_id)).should eq("hook-old")

    # 下一轮 delete 恢复：过期 webhook 清掉但行保留；>7 天行连同密文删除。
    vault.fail_deletes = false
    deleted2, cleared2 = dt.retention_sweep(now, vault)
    deleted2.should eq(1)
    cleared2.should eq(1)
    dt.incoming_exists?(old.event_id).should be_false
    vault.get("dingtalk", "main", RegStore.webhook_key(old.event_id)).should be_nil
    dt.incoming_exists?(expired.event_id).should be_true
    reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", expired.event_id).should eq(0)
    vault.get("dingtalk", "main", RegStore.webhook_key(expired.event_id)).should be_nil
    dt.incoming_webhook("main", expired.event_id, vault, now_ms).should be_nil
  end

  it "F3: delete_account retains inbox rows when any webhook delete fails, then retries" do
    root, store, _vault, dt = reg_env("delete-fail")
    vault = RegFailDeleteVault.new(root / "fail-delete.vault")
    hooked = reg_entry(event_id: "dingtalk:main:hooked", msg_id: "hooked",
      webhook: "hook-main")
    plain = reg_entry(event_id: "dingtalk:main:plain", msg_id: "plain")
    other = reg_entry(event_id: "dingtalk:other:hooked", msg_id: "hooked",
      account_id: "other", webhook: "hook-other")
    dt.incoming_save(hooked, vault).should be_true
    dt.incoming_save(plain, vault).should be_true
    dt.incoming_save(other, vault).should be_true

    dt.delete_account("main", vault)
    vault.delete_attempts.should eq(1)
    dt.incoming_exists?(hooked.event_id).should be_true
    dt.incoming_exists?(plain.event_id).should be_true
    dt.incoming_unpublished("main").map(&.event_id).should eq([hooked.event_id, plain.event_id])
    reg_db_int(store.db, "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", hooked.event_id).should eq(1)
    vault.get("dingtalk", "main", RegStore.webhook_key(hooked.event_id)).should eq("hook-main")
    dt.incoming_exists?(other.event_id).should be_true
    vault.get("dingtalk", "other", RegStore.webhook_key(other.event_id)).should eq("hook-other")

    vault.fail_deletes = false
    dt.delete_account("main", vault)
    dt.incoming_exists?(hooked.event_id).should be_false
    dt.incoming_exists?(plain.event_id).should be_false
    vault.get("dingtalk", "main", RegStore.webhook_key(hooked.event_id)).should be_nil
    dt.incoming_exists?(other.event_id).should be_true
    vault.get("dingtalk", "other", RegStore.webhook_key(other.event_id)).should eq("hook-other")
  end

  it "F4: malformed or non-object raw raises ArgumentError and leaves no row or vault entry" do
    _root, store, vault, dt = reg_env("bad-raw")
    bad_payloads = {
      "malformed" => "not-json",
      "array"     => "[1,2,3]",
      "scalar"    => "123",
      "null"      => "null",
    }
    bad_payloads.each do |tag, raw|
      event_id = "dingtalk:main:bad-#{tag}"
      entry = reg_entry(event_id: event_id, msg_id: "bad-#{tag}", raw: raw,
        webhook: "hook-bad-#{tag}")
      expect_raises(ArgumentError) { dt.incoming_save(entry, vault) }.message.to_s.should contain("dingtalk raw")
      dt.incoming_exists?(event_id).should be_false
      vault.get("dingtalk", "main", RegStore.webhook_key(event_id)).should be_nil
    end
    reg_db_int(store.db, "SELECT COUNT(*) FROM dingtalk_inbox").should eq(0)
  end

  it "F4: sanitize_raw recursively strips nested sessionWebhook values from raw" do
    _root, _store, vault, dt = reg_env("nested-raw")
    raw = %({"msgId":"nested-1","sessionWebhook":"top-secret","nested":{"sessionWebhook":"nested-secret","keep":"nested-ok"},"items":[{"sessionWebhook":"item-secret","ok":true},{"deep":{"sessionWebhook":"deep-secret"}}]})
    entry = reg_entry(event_id: "dingtalk:main:nested", msg_id: "nested-1",
      raw: raw, webhook: "hook-outer", expiry: 1_900_000_000_000_i64)
    dt.incoming_save(entry, vault).should be_true
    row = dt.incoming_find("main", entry.event_id) || fail("missing nested raw row")
    row.raw.should_not contain("sessionWebhook")
    ["top-secret", "nested-secret", "item-secret", "deep-secret"].each do |secret|
      row.raw.should_not contain(secret)
    end
    parsed = JSON.parse(row.raw)
    parsed["msgId"].as_s.should eq("nested-1")
    parsed["nested"]["keep"].as_s.should eq("nested-ok")
    parsed["items"][0]["ok"].as_bool.should be_true
    parsed["items"][0].as_h.has_key?("sessionWebhook").should be_false
    parsed["items"][1]["deep"].as_h.has_key?("sessionWebhook").should be_false
    vault.get("dingtalk", "main", RegStore.webhook_key(entry.event_id)).should eq("hook-outer")
    File.read(vault.file.to_s).should_not contain("hook-outer")
  end
end
