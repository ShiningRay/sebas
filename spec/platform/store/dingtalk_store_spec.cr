# spec-external-ok: 钉钉 Stream inbox 仓储断言，纯 SQLite + 真实
# EncryptedFileVault，零网络、零真实凭据（M10.3-WP2 #888，契约 §6/§8）。
require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/platform/store/dingtalk_store"
require "../../../src/platform/keys/vault"
require "../../../src/platform/keys/win_credential_manager"

alias DkNS = Sebas::Platform::Store
alias DkStore = DkNS::DingtalkStore

private def dk_store_env(tag : String)
  root = Path[Dir.tempdir, "sebas-dt-store-spec", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
  dt = DkStore.new(store.db)
  dt.ensure_runtime_schema
  {store, vault, dt}
end

private def dk_raw(msg_id : String = "m1", content : String = "hello",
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

private def dk_entry(event_id : String = "dingtalk:main:m1", msg_id : String = "m1",
                     content : String = "hello", raw : String? = nil,
                     webhook : String? = nil, expiry : Int64? = nil,
                     account_id : String = "main") : DkNS::DingtalkIncoming
  raw_json = raw || dk_raw(msg_id, content, webhook)
  DkNS::DingtalkIncoming.new(
    account_id: account_id, event_id: event_id, msg_id: msg_id,
    peer: "c2c:staff-1", chat_type: "p2p", conversation_id: "conv-1",
    conversation_type: 1, sender_staff_id: "staff-1", sender_corp_id: nil,
    sender_nick: nil, robot_code: nil, content: content, raw: raw_json,
    session_webhook: webhook, session_webhook_expired_time: expiry)
end

private def dk_db_int(db : ::DB::Database, sql : String, *args) : Int64
  value = 0_i64
  db.query(sql, *args) do |result_set|
    result_set.each { value = result_set.read(Int64) }
  end
  value
end

private def dk_db_raw(db : ::DB::Database, event_id : String) : String
  value = ""
  db.query("SELECT raw FROM dingtalk_inbox WHERE event_id = ?", event_id) do |result_set|
    result_set.each { value = result_set.read(String) }
  end
  value
end

describe DkStore do
  it "ensure_runtime_schema is idempotent and the inbox table is usable" do
    store, vault, dt = dk_store_env("schema")
    DkStore.ensure_runtime_schema(store.db)
    DkStore.ensure_runtime_schema(store.db)
    dt.ensure_runtime_schema

    tables = dk_db_int(store.db,
      "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'dingtalk_inbox'")
    tables.should eq(1)
    dt.incoming_save(dk_entry, vault).should be_true
    dt.incoming_exists?("dingtalk:main:m1").should be_true
  end

  it "incoming_save commits dispatched=0, strips webhook from raw, encrypts it in vault" do
    store, vault, dt = dk_store_env("save")
    webhook = "https://oapi.dingtalk.com/robot/sendBySession?session=hook-secret"
    expiry = 1_700_000_000_000_i64
    event_id = "dingtalk:main:m1"
    dt.incoming_save(dk_entry(webhook: webhook, expiry: expiry), vault).should be_true

    row = dt.incoming_find("main", event_id) || fail("expected saved row")
    row.dispatched.should eq(0)
    row.msg_id.should eq("m1")
    row.peer.should eq("c2c:staff-1")
    row.chat_type.should eq("p2p")
    row.conversation_id.should eq("conv-1")
    row.conversation_type.should eq(1)
    row.sender_staff_id.should eq("staff-1")
    row.content.should eq("hello")
    row.session_webhook_expired_time.should eq(expiry)
    row.raw.should_not contain(%("sessionWebhook"))
    row.raw.should_not contain("hook-secret")
    row.raw.should contain("m1")

    db_raw = dk_db_raw(store.db, event_id)
    db_raw.should_not contain(%("sessionWebhook"))
    db_raw.should_not contain("hook-secret")
    dk_db_int(store.db,
      "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?", event_id).should eq(1)

    vault.get("dingtalk", "main", DkStore.webhook_key(event_id)).should eq(webhook)
    File.read(vault.file.to_s).should_not contain("hook-secret") # 落盘为密文
    dt.incoming_webhook("main", event_id, vault, expiry - 1).should eq(webhook)

    # 防御性脱敏：即使调用方把 webhook 留在 raw 里，也不写进 SQLite。
    defense = dk_entry(event_id: "dingtalk:main:m2", msg_id: "m2", content: "defense",
      raw: dk_raw("m2", "defense", webhook: "raw-only-secret"))
    dt.incoming_save(defense, vault).should be_true
    drow = dt.incoming_find("main", "dingtalk:main:m2") || fail("expected sanitized row")
    drow.raw.should_not contain(%("sessionWebhook"))
    drow.raw.should_not contain("raw-only-secret")
    dk_db_int(store.db,
      "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?",
      defense.event_id).should eq(0)
    dt.incoming_webhook("main", defense.event_id, vault).should be_nil
  end

  it "duplicate event_id returns false and never overwrites row, raw, expiry or vault webhook" do
    store, vault, dt = dk_store_env("dup")
    event_id = "dingtalk:main:dup"
    dt.incoming_save(dk_entry(event_id: event_id, msg_id: "dup", content: "first",
      webhook: "hook-first", expiry: 111_i64), vault).should be_true

    dt.incoming_save(dk_entry(event_id: event_id, msg_id: "dup", content: "second",
      webhook: "hook-second", expiry: 222_i64), vault).should be_false
    dt.incoming_save(dk_entry(event_id: event_id, msg_id: "dup", content: "third"),
      vault).should be_false

    row = dt.incoming_find("main", event_id) || fail("expected duplicate row")
    row.content.should eq("first")
    row.raw.should contain("first")
    row.raw.should_not contain("second")
    row.session_webhook_expired_time.should eq(111_i64)
    row.dispatched.should eq(0)
    dk_db_int(store.db, "SELECT COUNT(*) FROM dingtalk_inbox").should eq(1)
    vault.get("dingtalk", "main", DkStore.webhook_key(event_id)).should eq("hook-first")
    dt.incoming_unpublished("main").size.should eq(1)
  end

  it "incoming_unpublished is account-scoped and ordered by insertion with limit" do
    _store, vault, dt = dk_store_env("pending")
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:m1", msg_id: "m1"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:m2", msg_id: "m2"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:m3", msg_id: "m3"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:other:o1", msg_id: "o1",
      account_id: "other"), vault).should be_true

    dt.incoming_unpublished("main").map(&.msg_id).should eq(["m1", "m2", "m3"])
    dt.incoming_unpublished("main", 2).map(&.msg_id).should eq(["m1", "m2"])
    dt.incoming_unpublished("main", 1).map(&.msg_id).should eq(["m1"])
    dt.incoming_unpublished("other").map(&.msg_id).should eq(["o1"])
    dt.incoming_unpublished("missing").should be_empty

    dt.incoming_mark_dispatched("dingtalk:main:m2")
    dt.incoming_unpublished("main").map(&.msg_id).should eq(["m1", "m3"])
    dt.incoming_unpublished("main", 1).map(&.msg_id).should eq(["m1"])
    dt.incoming_unpublished("other").map(&.msg_id).should eq(["o1"])
  end

  it "incoming_mark_dispatched flips only that row and leaves replay order intact" do
    _store, vault, dt = dk_store_env("mark")
    event_id = "dingtalk:main:m1"
    dt.incoming_save(dk_entry(event_id: event_id), vault).should be_true
    row = dt.incoming_find("main", event_id) || fail("expected row before dispatch")
    row.dispatched.should eq(0)

    dt.incoming_mark_dispatched(event_id)
    row = dt.incoming_find("main", event_id) || fail("expected row after dispatch")
    row.dispatched.should eq(1)
    dt.incoming_unpublished("main").should be_empty
    dt.incoming_exists?(event_id).should be_true

    # 已投递行仍受 UNIQUE 保护；重复回调不得把 dispatched 重置回 0。
    dt.incoming_save(dk_entry(event_id: event_id, content: "late"), vault).should be_false
    row = dt.incoming_find("main", event_id) || fail("expected row after duplicate")
    row.dispatched.should eq(1)

    dt.incoming_mark_dispatched(event_id)                # 幂等
    dt.incoming_mark_dispatched("dingtalk:main:missing") # 不存在不抛
    row = dt.incoming_find("main", event_id) || fail("expected row after repeated mark")
    row.dispatched.should eq(1)
  end

  it "incoming_webhook returns the decrypted webhook only before expiry" do
    _store, vault, dt = dk_store_env("webhook")
    now = 1_800_000_000_000_i64
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:live", msg_id: "live",
      webhook: "hook-live", expiry: now + 60_000), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:edge", msg_id: "edge",
      webhook: "hook-edge", expiry: now), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:expired", msg_id: "expired",
      webhook: "hook-expired", expiry: now - 1), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:no-expiry", msg_id: "no-expiry",
      webhook: "hook-no-expiry"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: "dingtalk:main:no-webhook", msg_id: "no-webhook"),
      vault).should be_true

    dt.incoming_webhook("main", "dingtalk:main:live", vault, now).should eq("hook-live")
    dt.incoming_webhook("main", "dingtalk:main:live", vault, now + 59_999).should eq("hook-live")
    dt.incoming_webhook("main", "dingtalk:main:live", vault, now + 60_000).should be_nil
    dt.incoming_webhook("main", "dingtalk:main:edge", vault, now).should be_nil
    dt.incoming_webhook("main", "dingtalk:main:expired", vault, now).should be_nil
    dt.incoming_webhook("main", "dingtalk:main:no-expiry", vault, now).should eq("hook-no-expiry")
    dt.incoming_webhook("main", "dingtalk:main:no-webhook", vault, now).should be_nil
    dt.incoming_webhook("other", "dingtalk:main:live", vault, now).should be_nil
    dt.incoming_webhook("main", "dingtalk:main:missing", vault, now).should be_nil
  end

  it "retention_sweep clears expired webhooks, keeps fresh rows, deletes rows older than 7 days" do
    store, vault, dt = dk_store_env("retention")
    now = ::Time.utc
    now_ms = now.to_unix_ms
    old_ms = now_ms - 8_i64 * 24 * 3600 * 1000

    fresh_expired = dk_entry(event_id: "dingtalk:main:fresh-expired",
      msg_id: "fresh-expired", content: "e", webhook: "hook-fresh-expired",
      expiry: now_ms - 1000)
    fresh_live = dk_entry(event_id: "dingtalk:main:fresh-live", msg_id: "fresh-live",
      content: "l", webhook: "hook-fresh-live", expiry: now_ms + 3_600_000)
    fresh_plain = dk_entry(event_id: "dingtalk:main:fresh-plain", msg_id: "fresh-plain",
      content: "p")
    old_present = dk_entry(event_id: "dingtalk:main:old-present", msg_id: "old-present",
      content: "o", webhook: "hook-old-present", expiry: now_ms + 3_600_000)
    old_plain = dk_entry(event_id: "dingtalk:main:old-plain", msg_id: "old-plain",
      content: "q")
    [fresh_expired, fresh_live, fresh_plain, old_present, old_plain].each do |entry|
      dt.incoming_save(entry, vault).should be_true
    end
    dt.incoming_mark_dispatched(old_plain.event_id)
    [old_present, old_plain].each do |entry|
      store.db.exec("UPDATE dingtalk_inbox SET created_at_ms = ? WHERE event_id = ?",
        old_ms, entry.event_id)
    end

    deleted, cleared = dt.retention_sweep(now, vault)
    deleted.should eq(2)
    cleared.should eq(1)

    # 未过期 webhook 保留；过期的清掉但行不删（未投递行仍在 7 天保留期内）。
    dt.incoming_exists?("dingtalk:main:fresh-expired").should be_true
    dk_db_int(store.db,
      "SELECT webhook_present FROM dingtalk_inbox WHERE event_id = ?",
      "dingtalk:main:fresh-expired").should eq(0)
    vault.get("dingtalk", "main", DkStore.webhook_key("dingtalk:main:fresh-expired")).should be_nil
    dt.incoming_webhook("main", "dingtalk:main:fresh-expired", vault, now_ms).should be_nil

    dt.incoming_exists?("dingtalk:main:fresh-live").should be_true
    dt.incoming_webhook("main", "dingtalk:main:fresh-live", vault, now_ms)
      .should eq("hook-fresh-live")
    vault.get("dingtalk", "main", DkStore.webhook_key("dingtalk:main:fresh-live"))
      .should eq("hook-fresh-live")
    dt.incoming_exists?("dingtalk:main:fresh-plain").should be_true

    # 超过 7 天的行连同 vault 密文一起删除（含未投递行）。
    dt.incoming_exists?("dingtalk:main:old-present").should be_false
    dt.incoming_exists?("dingtalk:main:old-plain").should be_false
    dt.incoming_find("main", "dingtalk:main:old-present").should be_nil
    vault.get("dingtalk", "main", DkStore.webhook_key("dingtalk:main:old-present")).should be_nil
    dt.incoming_unpublished("main").map(&.event_id).should eq([
      "dingtalk:main:fresh-expired",
      "dingtalk:main:fresh-live",
      "dingtalk:main:fresh-plain",
    ])
    dk_db_int(store.db, "SELECT COUNT(*) FROM dingtalk_inbox").should eq(3)
  end

  it "delete_account removes only that account's inbox rows and vault webhooks" do
    store, vault, dt = dk_store_env("delete")
    main_hook = "dingtalk:main:with-hook"
    main_plain = "dingtalk:main:plain"
    other_hook = "dingtalk:other:with-hook"
    dt.incoming_save(dk_entry(event_id: main_hook, msg_id: "with-hook",
      webhook: "hook-main"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: main_plain, msg_id: "plain"), vault).should be_true
    dt.incoming_save(dk_entry(event_id: other_hook, msg_id: "with-hook", account_id: "other",
      webhook: "hook-other"), vault).should be_true

    dt.delete_account("main", vault)
    dt.incoming_exists?(main_hook).should be_false
    dt.incoming_exists?(main_plain).should be_false
    dt.incoming_unpublished("main").should be_empty
    vault.get("dingtalk", "main", DkStore.webhook_key(main_hook)).should be_nil
    vault.get("dingtalk", "main", DkStore.webhook_key(main_plain)).should be_nil

    # 其他账号不受影响。
    dt.incoming_exists?(other_hook).should be_true
    vault.get("dingtalk", "other", DkStore.webhook_key(other_hook)).should eq("hook-other")
    dt.incoming_unpublished("other").size.should eq(1)
    dk_db_int(store.db, "SELECT COUNT(*) FROM dingtalk_inbox").should eq(1)

    dt.delete_account("main", vault) # 再删一次幂等
    dt.delete_account("missing", vault)
  end
end
