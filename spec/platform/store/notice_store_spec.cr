require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/orchestration/notices/notices"
require "../../../src/platform/store/store"
require "../../../src/platform/store/schema_migrations"

module NoticeStoreSpecHelper
  def self.dir(name : String) : Path
    dir = Path[Dir.tempdir, "sebas-notice-store-spec", name]
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    dir
  end

  def self.store(name : String) : {::Sebas::Platform::Store::Store, Path}
    dir = dir(name)
    path = dir / "sebas.db"
    {::Sebas::Platform::Store::Store.new(path), path}
  end

  def self.raw_db(path : Path) : ::DB::Database
    ::DB.open("sqlite3:#{path.to_s.gsub('\\', '/')}?initial_pool_size=1&max_pool_size=1")
  end

  def self.broadcast(id : String, created_at : String = "2026-12-25T01:00:00Z",
                     targets : Array(String) = ["a", "b"]) : ::Sebas::Orchestration::Notices::Broadcast
    ::Sebas::Orchestration::Notices::Broadcast.new(
      id, "operator", "info", nil, "body for #{id}", "operator", created_at, targets
    )
  end

  def self.delivery(b : ::Sebas::Orchestration::Notices::Broadcast, agent : String,
                    status : String = "rejected", reason : String? = "admission_rejected") : ::Sebas::Orchestration::Notices::BroadcastDelivery
    ::Sebas::Orchestration::Notices::BroadcastDelivery.new(
      b.broadcast_id, agent, b.delivery_id_for(agent), b.session_key_for(agent),
      status, reason, nil, "2026-12-25T01:00:00Z"
    )
  end

  def self.columns(store : ::Sebas::Platform::Store::Store, table : String) : Array(String)
    names = [] of String
    store.db.query("PRAGMA table_info(#{table})") do |result_set|
      result_set.each do
        result_set.read(Int64)
        names << result_set.read(String)
        result_set.read(String)
        result_set.read(Int64)
        result_set.read(String?)
        result_set.read(Int64)
      end
    end
    names
  end
end

module Sebas
  module Platform
    module Store
      describe "NoticeStoreMethods 与 v23 迁移（M12.6-WP1 #1065 E4）" do
        it "E4 v23 从 v22 旧库前推：新表/索引生效、旧表数据不变、重放幂等" do
          dir = NoticeStoreSpecHelper.dir("v23-migration")
          path = dir / "sebas.db"
          begin
            db = NoticeStoreSpecHelper.raw_db(path)
            migrations = MIGRATIONS.select { |migration| migration.version <= 22 }
            migrations.last.version.should eq(22)
            SchemaMigrator.migrate(db, migrations).should eq((1..22).to_a)
            db.exec(
              "INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?)",
              "legacy:memo", "legacy-value", "2026-12-01T00:00:00Z"
            )
            db.close

            store = Store.new(path)
            begin
              MIGRATIONS.last.version.should eq(23)
              SchemaMigrator.current_version(store.db).should eq(23)
              store.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy:memo").should eq("legacy-value")
              SchemaMigrator.migrate(store.db).should eq([] of Int32)
              NoticeStoreSpecHelper.columns(store, "broadcasts").should eq([
                "broadcast_id", "fingerprint", "kind", "severity", "title", "body",
                "source", "created_at", "targets_snapshot",
              ])
              NoticeStoreSpecHelper.columns(store, "broadcast_deliveries").should eq([
                "broadcast_id", "agent_id", "delivery_id", "session_key", "status",
                "reason", "batch_id", "updated_at",
              ])
              indexes = [] of String
              store.db.query(
                "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN (?, ?)",
                "idx_broadcasts_created_at", "idx_broadcast_deliveries_status"
              ) do |result_set|
                result_set.each { indexes << result_set.read(String) }
              end
              indexes.sort.should eq(["idx_broadcast_deliveries_status", "idx_broadcasts_created_at"])
              store.insert_broadcast(NoticeStoreSpecHelper.broadcast("bcast:migrate-1", targets: ["a"]))
              store.close
            rescue ex
              store.close unless store.closed?
              raise ex
            end

            reopened = Store.new(path)
            begin
              SchemaMigrator.current_version(reopened.db).should eq(23)
              SchemaMigrator.migrate(reopened.db).should eq([] of Int32)
              reopened.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy:memo").should eq("legacy-value")
              reopened.broadcast("bcast:migrate-1").targets_snapshot.should eq(["a"])
              reopened.broadcast_count.should eq(1)
            ensure
              reopened.close
            end
          ensure
            FileUtils.rm_rf(dir)
          end
        end

        it "E4 写入/按 id 读取/最近列表/计数/按目标更新状态与别名" do
          store, path = NoticeStoreSpecHelper.store("crud")
          begin
            b1 = NoticeStoreSpecHelper.broadcast("bcast:store-1", "2026-12-25T01:00:00Z", ["a", "b"])
            b2 = NoticeStoreSpecHelper.broadcast("bcast:store-2", "2026-12-25T02:00:00Z", ["a"])
            store.insert_broadcast(b1)
            store.insert_broadcast(b2, "custom-fingerprint")
            store.broadcast?("missing").should be_nil
            expect_raises(StoreError) { store.broadcast("missing") }
            store.broadcast("bcast:store-1").body.should eq("body for bcast:store-1")
            store.broadcast("bcast:store-1").targets_snapshot.should eq(["a", "b"])
            store.broadcast_fingerprint("bcast:store-1").should eq(b1.fingerprint)
            store.broadcast_fingerprint("bcast:store-2").should eq("custom-fingerprint")
            store.broadcast_fingerprint("missing").should be_nil

            store.broadcasts(10).map(&.broadcast_id).should eq(["bcast:store-2", "bcast:store-1"])
            store.recent_broadcasts(1).map(&.broadcast_id).should eq(["bcast:store-2"])
            store.broadcasts(1, 1).map(&.broadcast_id).should eq(["bcast:store-1"])
            store.broadcasts(0).should be_empty
            store.broadcast_count.should eq(2)
            store.count_broadcasts.should eq(2)
            expect_raises(StoreError) { store.broadcasts(-1) }
            expect_raises(StoreError) { store.broadcasts(10, -1) }
            expect_raises(::SQLite3::Exception) { store.insert_broadcast(b1) }

            # create_broadcast_with_deliveries：原子写一行广播 + 每目标占位行；
            # 同 id 第二次返回 false 且不覆盖/不新增。
            b3 = NoticeStoreSpecHelper.broadcast("bcast:store-3", "2026-12-25T03:00:00Z", ["b", "a"])
            store.create_broadcast_with_deliveries(b3, b3.fingerprint).should be_true
            store.insert_broadcast_with_deliveries(b3, b3.fingerprint).should be_false
            store.deliveries("bcast:store-3").map(&.agent_id).should eq(["a", "b"])
            store.deliveries("bcast:store-3").each do |delivery|
              delivery.status.should eq("rejected")
              delivery.reason.should eq("admission_rejected")
              delivery.batch_id.should be_nil
              delivery.delivery_id.should eq("notice:bcast:store-3:#{delivery.agent_id}")
            end
            store.broadcast_count.should eq(3)

            store.update_broadcast_delivery(
              "bcast:store-3", "a", "accepted", nil, "batch-a", "2026-12-25T03:01:00Z"
            ).should be_true
            store.update_delivery("bcast:store-3", "b", "skipped", "unknown_agent").should be_true
            store.update_delivery_status("bcast:store-3", "b", "skipped", "session_archived").should be_true
            store.update_broadcast_delivery_status(
              "bcast:store-3", "b", "rejected", "admission_rejected"
            ).should be_true
            store.update_broadcast_delivery("missing", "a", "accepted").should be_false

            expect_raises(::Sebas::Orchestration::Notices::ValidationError) do
              store.update_broadcast_delivery("bcast:store-3", "a", "accepted", "unexpected")
            end
            expect_raises(::Sebas::Orchestration::Notices::ValidationError) do
              store.update_broadcast_delivery("bcast:store-3", "b", "skipped", "bad_reason")
            end
            expect_raises(::Sebas::Orchestration::Notices::ValidationError) do
              store.update_broadcast_delivery("bcast:store-3", "b", "bogus")
            end

            store.delivery?("bcast:store-3", "a").should_not be_nil
            store.broadcast_delivery?("bcast:store-3", "a").should_not be_nil
            store.delivery("bcast:store-3", "a").status.should eq("accepted")
            store.broadcast_delivery("bcast:store-3", "a").batch_id.should eq("batch-a")
            expect_raises(StoreError) { store.delivery("bcast:store-3", "missing") }
            store.broadcast_deliveries("bcast:store-3").map(&.agent_id).should eq(["a", "b"])
            store.list_deliveries("bcast:store-3").map(&.agent_id).should eq(["a", "b"])
            store.deliveries_by_status("accepted").map(&.agent_id).should eq(["a"])
            store.deliveries_by_status("rejected", "bcast:store-3").map(&.agent_id).should eq(["b"])
            expect_raises(StoreError) { store.deliveries_by_status("bogus") }
            store.delivery_count.should eq(2)
            store.delivery_count("bcast:store-3").should eq(2)
            store.delivery_count("bcast:store-3", "accepted").should eq(1)
            store.count_deliveries("bcast:store-3", "rejected").should eq(1)
            store.broadcast_delivery_count.should eq(2)
            expect_raises(StoreError) { store.delivery_count(nil, "bogus") }
            store.delivery_status_counts("bcast:store-3").should eq(
              {"accepted" => 1_i64, "rejected" => 1_i64, "skipped" => 0_i64}
            )
            store.delivery_counts_by_status("bcast:store-3").should eq(
              {"accepted" => 1_i64, "rejected" => 1_i64, "skipped" => 0_i64}
            )
            store.close

            reopened = Store.new(path)
            begin
              reopened.broadcast_count.should eq(3)
              reopened.delivery_count("bcast:store-3").should eq(2)
              reopened.delivery("bcast:store-3", "a").status.should eq("accepted")
              reopened.delivery("bcast:store-3", "a").batch_id.should eq("batch-a")
              reopened.delivery("bcast:store-3", "b").reason.should eq("admission_rejected")
              reopened.broadcast("bcast:store-1").body.should eq("body for bcast:store-1")
            ensure
              reopened.close
            end
          ensure
            FileUtils.rm_rf(path.parent)
          end
        end

        it "E4 主键/UNIQUE/CHECK 与 delivery_id 确定性在 DB 级生效" do
          store, path = NoticeStoreSpecHelper.store("constraints")
          begin
            b1 = NoticeStoreSpecHelper.broadcast("bcast:c1", targets: ["a", "b"])
            b2 = NoticeStoreSpecHelper.broadcast("bcast:c2", targets: ["a"])
            store.create_broadcast_with_deliveries(b1, b1.fingerprint).should be_true
            store.create_broadcast_with_deliveries(b2, b2.fingerprint).should be_true

            # 主键 (broadcast_id, agent_id) 拒绝重复行（即使 delivery_id 不同）。
            duplicate_pk = ::Sebas::Orchestration::Notices::BroadcastDelivery.new(
              "bcast:c1", "a", "notice:other:a", "agent:a:internal:notice:system",
              "accepted", nil, nil, "2026-12-25T01:00:00Z"
            )
            expect_raises(::SQLite3::Exception) { store.insert_delivery(duplicate_pk) }

            # delivery_id UNIQUE 跨广播也拒绝复用。
            duplicate_delivery_id = ::Sebas::Orchestration::Notices::BroadcastDelivery.new(
              "bcast:c2", "b", "notice:bcast:c1:a", "agent:b:internal:notice:system",
              "accepted", nil, nil, "2026-12-25T01:00:00Z"
            )
            expect_raises(::SQLite3::Exception) { store.insert_delivery(duplicate_delivery_id) }

            # DB CHECK：severity / status / reason 组合闭集。
            expect_raises(::SQLite3::Exception) do
              store.db.exec(
                "INSERT INTO broadcasts (broadcast_id, fingerprint, kind, severity, title, body, source, created_at, targets_snapshot) " \
                "VALUES ('bcast:bad-sev', 'fp', 'operator', 'fatal', NULL, 'b', 'operator', '2026-01-01T00:00:00Z', '[]')"
              )
            end
            expect_raises(::SQLite3::Exception) do
              store.db.exec(
                "UPDATE broadcast_deliveries SET status = 'pending' WHERE broadcast_id = 'bcast:c1' AND agent_id = 'a'"
              )
            end
            expect_raises(::SQLite3::Exception) do
              store.db.exec(
                "UPDATE broadcast_deliveries SET status = 'accepted', reason = 'admission_rejected' " \
                "WHERE broadcast_id = 'bcast:c1' AND agent_id = 'a'"
              )
            end
            expect_raises(::SQLite3::Exception) do
              store.db.exec(
                "UPDATE broadcast_deliveries SET status = 'skipped', reason = 'other' " \
                "WHERE broadcast_id = 'bcast:c1' AND agent_id = 'a'"
              )
            end
            expect_raises(::SQLite3::Exception) do
              store.db.exec(
                "UPDATE broadcast_deliveries SET status = 'rejected', reason = 'other' " \
                "WHERE broadcast_id = 'bcast:c1' AND agent_id = 'a'"
              )
            end
            store.delivery("bcast:c1", "a").status.should eq("rejected")
            store.delivery("bcast:c1", "a").reason.should eq("admission_rejected")
          ensure
            store.close
            FileUtils.rm_rf(path.parent)
          end
        end
      end
    end
  end
end
