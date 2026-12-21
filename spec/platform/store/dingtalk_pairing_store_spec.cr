# spec-external-ok: 钉钉 owner 配对记录仓储断言，纯 SQLite 零网络、零真实凭据
# （M10.3-WP4 #890；dingtalk-channel-onboarding.md §8）。
require "spec"
require "file_utils"
require "../../../src/platform/store/store"
require "../../../src/platform/store/dingtalk_pairing_store"

alias DpStore = Sebas::Platform::Store::DingtalkPairingStore

private def dp_env(tag : String)
  root = Path[Dir.tempdir, "sebas-dt-pairing-store", "#{tag}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
  pairing = DpStore.new(store.db)
  {root, store, pairing}
end

private def dp_create(store : DpStore, account : String = "main", hash : String = "hash-1",
                      now : Int64 = 1_000_i64, expires : Int64 = 601_000_i64,
                      agent : String = "main", max : Int32 = 5) : Int64
  store.create_active(account, hash, "salt-1", agent, max, expires, now)
end

describe DpStore do
  it "create_active persists only hash/salt metadata and one active per account" do
    root, store, pairing = dp_env("one-active")
    first = dp_create(pairing, hash: "hash-first")
    second = dp_create(pairing, hash: "hash-second", now: 2_000_i64, expires: 602_000_i64)

    second.should_not eq(first)
    first_row = pairing.find(first) || fail("missing first row")
    first_row.status.should eq("superseded")
    first_row.terminal_at_ms.should eq(2_000_i64)
    active = pairing.active_for("main") || fail("missing active")
    active.id.should eq(second)
    active.code_hash.should eq("hash-second")
    active.salt.should eq("salt-1")
    active.failed_attempts.should eq(0)
    active.agent_id.should eq("main")
    pairing.records_for("main").size.should eq(2)
    pairing.active_for("other").should be_nil
    store.close
    FileUtils.rm_rf(root)
  end

  it "consume is atomic single-use: only the first consume succeeds" do
    root, store, pairing = dp_env("consume")
    id = dp_create(pairing)
    pairing.consume(id, 1_500_i64).should be_true
    pairing.consume(id, 1_501_i64).should be_false
    row = pairing.find(id) || fail("missing row")
    row.status.should eq("used")
    row.terminal_at_ms.should eq(1_500_i64)
    pairing.active_for("main").should be_nil
    pairing.consume(99_999_i64, 1_500_i64).should be_false
    store.close
    FileUtils.rm_rf(root)
  end

  it "update_attempt records failures/window and only active rows transition" do
    root, store, pairing = dp_env("attempt")
    id = dp_create(pairing)
    pairing.update_attempt(id, 3, 1_000_i64, 3, "active", nil, 1_200_i64).should be_true
    row = pairing.find(id) || fail("missing row")
    row.failed_attempts.should eq(3)
    row.rate_window_started_ms.should eq(1_000_i64)
    row.rate_window_attempts.should eq(3)
    row.status.should eq("active")

    pairing.update_attempt(id, 5, 1_000_i64, 4, "exhausted", 1_300_i64, 1_300_i64).should be_true
    terminal = pairing.find(id) || fail("missing terminal row")
    terminal.status.should eq("exhausted")
    terminal.terminal_at_ms.should eq(1_300_i64)
    pairing.update_attempt(id, 6, 1_000_i64, 5, "active", nil, 1_400_i64).should be_false
    store.close
    FileUtils.rm_rf(root)
  end

  it "invalidate accepts terminal statuses only and never revives a terminal row" do
    root, store, pairing = dp_env("invalidate")
    id = dp_create(pairing)
    expect_raises(ArgumentError) { pairing.invalidate(id, "active", 1_100_i64) }
    expect_raises(ArgumentError) { pairing.invalidate(id, "bogus", 1_100_i64) }
    pairing.invalidate(id, "expired", 1_100_i64).should be_true
    pairing.invalidate(id, "expired", 1_200_i64).should be_false
    pairing.consume(id, 1_300_i64).should be_false
    row = pairing.find(id) || fail("missing row")
    row.status.should eq("expired")
    row.terminal_at_ms.should eq(1_100_i64)
    store.close
    FileUtils.rm_rf(root)
  end
end
