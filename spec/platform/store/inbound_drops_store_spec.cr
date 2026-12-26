require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"
require "../../../src/platform/store/schema_migrations"

private def drops_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-inbound-drops", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

module Sebas
  describe "inbound_drops 表与读写（M12.3-WP3 #1040）" do
    it "v25 从 v24 前推：表列/索引正确、旧表数据保留、重放幂等" do
      dir = drops_dir("migration")
      path = dir / "sebas.db"
      db = ::DB.open("sqlite3:#{path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
      begin
        Platform::Store::SchemaMigrator.migrate(db, Platform::Store::MIGRATIONS.select { |migration| migration.version <= 24 }).should eq((1..24).to_a)
        db.exec("INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?)", "legacy", "v", "2026-01-01T00:00:00Z")
      ensure
        db.close
      end

      store = Platform::Store::Store.new(path)
      begin
        Platform::Store::MIGRATIONS.last.version.should eq(26)
        Platform::Store::SchemaMigrator.current_version(store.db).should eq(26)
        Platform::Store::SchemaMigrator.migrate(store.db).should eq([] of Int32)
        store.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy").should eq("v")
        cols = [] of String
        store.db.query("PRAGMA table_info(inbound_drops)") do |result_set|
          result_set.each do
            result_set.read(Int64)
            cols << result_set.read(String)
            result_set.read(String)
            result_set.read(Int64)
            result_set.read(String?)
            result_set.read(Int64)
          end
        end
        cols.should eq(["id", "event_id", "session_key", "channel_type", "account_id", "peer",
                        "reason", "bytes", "created_at", "notified_at"])
        index_names = [] of String
        store.db.query("SELECT name FROM sqlite_master WHERE type = 'index' AND tbl_name = 'inbound_drops'") do |result_set|
          result_set.each { index_names << result_set.read(String) }
        end
        index_names.should contain("idx_inbound_drops_session_notified")
        store.inbound_drops_count.should eq(0)
      ensure
        store.close
      end
    end

    it "写入/按 created_at 倒序查询/会话过滤/通知标记幂等/未通知查询；不存正文列" do
      dir = drops_dir("crud")
      store = Platform::Store::Store.new(dir / "sebas.db")
      begin
        id1 = store.record_inbound_drop("evt-1", "agent:main:acc:email:a@example.com", "email", "acc",
          "a@example.com", "no_binding", 5, "2026-12-25T01:00:00Z")
        id2 = store.record_inbound_drop("evt-2", "agent:main:acc:email:b@example.com", "email", "acc",
          "b@example.com", "admission_rejected", 7, "2026-12-25T02:00:00Z")
        id3 = store.record_inbound_drop("evt-3", "agent:main:acc:email:a@example.com", "email", "acc",
          "a@example.com", "admission_rejected", 9, "2026-12-25T03:00:00Z")
        store.record_inbound_drop("evt-4", nil, "email", "acc", "c@example.com", "no_binding", 3,
          created_at: "2026-12-25T04:00:00Z")

        all = store.inbound_drops(50)
        all.map(&.event_id).should eq(["evt-4", "evt-3", "evt-2", "evt-1"])
        all.last.id.should eq(id1)
        all.last.bytes.should eq(5)
        all.last.notified_at.should be_nil
        all[all.size - 2].id.should eq(id2)
        all[1].id.should eq(id3)

        filtered = store.inbound_drops(50, "agent:main:acc:email:a@example.com")
        filtered.map(&.event_id).should eq(["evt-3", "evt-1"])
        store.inbound_drops(1).map(&.event_id).should eq(["evt-4"])

        pending = store.unnotified_inbound_drops("agent:main:acc:email:a@example.com")
        pending.map(&.event_id).should eq(["evt-1", "evt-3"])
        store.mark_inbound_drop_notified(id1, "2026-12-25T05:00:00Z").should be_true
        store.mark_inbound_drop_notified(id1, "2026-12-25T06:00:00Z").should be_false
        store.inbound_drop(id1).try(&.notified_at).should eq("2026-12-25T05:00:00Z")
        store.unnotified_inbound_drops("agent:main:acc:email:a@example.com").map(&.event_id).should eq(["evt-3"])

        changed = store.mark_inbound_drops_notified([id3], "2026-12-25T07:00:00Z")
        changed.should eq(1)
        store.unnotified_inbound_drops("agent:main:acc:email:a@example.com").should be_empty
        store.inbound_drops_for_session("agent:main:acc:email:a@example.com").size.should eq(2)
        store.inbound_drops_count("agent:main:acc:email:b@example.com").should eq(1)
        store.delete_inbound_drops("agent:main:acc:email:b@example.com").should eq(1)
        store.inbound_drops_count.should eq(3)
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
