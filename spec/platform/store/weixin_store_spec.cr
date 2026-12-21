# spec-external-ok: 零网络，纯 SQLite/vault 仓储行为（M10.2-WP4 #878）。
require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/platform/store/weixin_store"
require "../../../src/platform/keys/win_credential_manager"

describe Sebas::Platform::Store::WeixinStore do
  it "ensure_runtime_schema 幂等建表并支持完整读写闭环" do
    root = Path[Dir.tempdir, "sebas-wx-store-spec", Random::Secure.hex(4)]
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
    db = store.db

    # 幂等：两次执行不抛错
    ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(db)
    ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(db)

    wx = ::Sebas::Platform::Store::WeixinStore.new(db)
    entries = [{"weixin:personal:1", %({"message_type":1,"content":"hi"})}]

    accepted = wx.weixin_save_incoming("personal", "buf-1", entries)
    accepted.size.should eq(1)
    accepted2 = wx.weixin_save_incoming("personal", "buf-1", entries)
    accepted2.size.should eq(0) # UNIQUE 兜底
    wx.weixin_cursor("personal").should eq("buf-1")
    wx.weixin_unpublished("personal").size.should eq(1)

    wx.weixin_mark_dispatched("weixin:personal:1")
    wx.weixin_unpublished("personal").should be_empty
    wx.weixin_cursor("personal").should eq("buf-1")
  end

  it "context 存取与 LRU 触碰" do
    root = Path[Dir.tempdir, "sebas-wx-store-spec", "ctx-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
    ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(store.db)
    wx = ::Sebas::Platform::Store::WeixinStore.new(store.db)
    now = ::Time.utc

    wx.weixin_context_save("weixin:personal:1", "personal", "ou_peer", "run-1", now)
    ctx = wx.weixin_context_find("weixin:personal:1", now)
    ctx = ctx.should_not be_nil
    ctx.peer.should eq("ou_peer")
    ctx.run_id.should eq("run-1")

    # LRU 触碰：读后 last_used_at 前推（>= 原）
    touched = wx.weixin_context_find("weixin:personal:1", now + 1.hour)
    touched.should_not be_nil
  end

  it "retention sweep：7 天 inbox / 24h context LRU / 终态 outbox 7 天" do
    root = Path[Dir.tempdir, "sebas-wx-store-spec", "ret-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
    ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(store.db)
    wx = ::Sebas::Platform::Store::WeixinStore.new(store.db)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
    now = ::Time.utc

    entries = [{"weixin:ret:1", "{}"}]
    wx.weixin_save_incoming("ret", "old-buf", entries)
    # 把 inbox.created_at 拨回 8 天前
    store.db.exec("UPDATE weixin_inbox SET created_at = ?", (now - 8.days).to_rfc3339)
    wx.weixin_context_save("weixin:ret:ctx", "ret", "ou_p", nil, now - 25.hours)
    wx.weixin_outbox_enqueue("k", 0, "c", "x", "weixin:ret:ctx", now - 8.days)
    pending = wx.weixin_outbox_pending
    pending.size.should eq(1)
    wx.weixin_outbox_settle(pending[0].id, "sent")

    wx.weixin_retention_sweep(now, vault)

    wx.weixin_unpublished("ret").should be_empty
    wx.weixin_context_find("weixin:ret:ctx", now).should be_nil
    wx.weixin_outbox_pending.should be_empty
  end

  it "删除账号立即清理三表与 vault ctx 条目" do
    root = Path[Dir.tempdir, "sebas-wx-store-spec", "del-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(root)
    Dir.mkdir_p(root)
    store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
    ::Sebas::Platform::Store::WeixinStore.ensure_runtime_schema(store.db)
    wx = ::Sebas::Platform::Store::WeixinStore.new(store.db)
    vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(root / "secrets.vault", nil)
    vault.set("weixin", "personal", "ctx:weixin:personal:1", "tok")

    entries = [{"weixin:personal:1", "{}"}]
    wx.weixin_save_incoming("personal", "b", entries)
    wx.weixin_cursor_set("personal", "buf-x")
    wx.weixin_context_save("weixin:personal:1", "personal", "ou_p", nil, ::Time.utc)
    wx.weixin_delete_account("personal", vault)

    wx.weixin_unpublished("personal").should be_empty
    wx.weixin_cursor("personal").should be_empty
    vault.get("weixin", "personal", "ctx:weixin:personal:1").should be_nil
  end
end
