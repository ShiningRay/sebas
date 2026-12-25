require "spec"
require "file_utils"
require "digest/sha256"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"
require "../../../src/platform/store/schema_migrations"

module InboundRawStoreSpecHelper
  def self.dir(name : String) : Path
    dir = Path[Dir.tempdir, "sebas-inbound-raw-store", "#{name}-#{Random::Secure.hex(4)}"]
    FileUtils.rm_rf(dir)
    Dir.mkdir_p(dir)
    dir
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

  def self.index_columns(store : ::Sebas::Platform::Store::Store, index : String) : Array(String)
    names = [] of String
    store.db.query("PRAGMA index_info(#{index})") do |result_set|
      result_set.each do
        result_set.read(Int64)
        result_set.read(Int64)
        names << result_set.read(String)
      end
    end
    names
  end
end

module Sebas
  module Platform
    module Store
      describe "InboundRawStoreMethods 与 v24 迁移（M12.3-WP2 #1039 E8）" do
        it "v24 从 v23 旧库前推：inbound_raw 表/索引生效、旧数据保留、重开回读" do
          dir = InboundRawStoreSpecHelper.dir("migration")
          path = dir / "sebas.db"
          begin
            db = ::DB.open("sqlite3:#{path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
            begin
              SchemaMigrator.migrate(db, MIGRATIONS[0, 23]).should eq((1..23).to_a)
              db.exec("INSERT INTO memos (key, value, created_at) VALUES (?, ?, ?)",
                "legacy:inbound-raw", "kept", "2026-12-01T00:00:00Z")
            ensure
              db.close
            end

            store = Store.new(path)
            begin
              MIGRATIONS.last.version.should eq(25)
              SchemaMigrator.current_version(store.db).should eq(25)
              InboundRawStoreSpecHelper.columns(store, "inbound_raw").should eq([
                "event_id", "session_key", "channel_type", "account_id", "peer",
                "bytes", "sha256", "path", "received_at",
              ])
              InboundRawStoreSpecHelper.index_columns(store, "idx_inbound_raw_session_received_at")
                .should eq(["session_key", "received_at"])
              store.db.scalar("SELECT value FROM memos WHERE key = ?", "legacy:inbound-raw").should eq("kept")
              SchemaMigrator.migrate(store.db).should eq([] of Int32)

              raw = "From: a@example.com\r\nSubject: migrated\r\n\r\nbody\r\n"
              rel = store.write_inbound_raw_file("evt-migrate", raw)
              store.record_inbound_raw("evt-migrate", "sess-a", "email", "acc", "a@example.com").should be_true
              store.close
              reopened = Store.new(path)
              begin
                SchemaMigrator.current_version(reopened.db).should eq(25)
                row = reopened.inbound_raw("evt-migrate")
                row.path.should eq(rel)
                row.bytes.should eq(raw.bytesize)
                reopened.read_inbound_raw_file(row.path).should_not be_nil
              ensure
                reopened.close
              end
            rescue ex
              store.close unless store.closed?
              raise ex
            end
          ensure
            FileUtils.rm_rf(dir)
          end
        end

        it "原件文件按 event_id sha256 命名、原子写入、目录/文件权限正确且无临时残留" do
          dir = InboundRawStoreSpecHelper.dir("files")
          store = Store.new(dir / "sebas.db")
          begin
            event_id = "email:test-acc:1:42"
            raw = "From: Alice <alice@example.com>\r\nSubject: raw\r\n\r\nhello raw bytes\r\n"
            rel = store.write_inbound_raw_file(event_id, raw)
            hash = Digest::SHA256.hexdigest(event_id)
            rel.should eq("inbound_raw/#{hash}.eml")
            target = dir / rel
            File.exists?(target).should be_true
            File.read(target).should eq(raw)
            Dir.children(dir / "inbound_raw").should eq(["#{hash}.eml"])
            store.inbound_raw_relative_path(event_id).should eq(rel)
            store.inbound_raw_file_path(event_id).should eq(dir / "inbound_raw" / "#{hash}.eml")
            store.inbound_raw_file_exists?(event_id).should be_true
            (store.read_inbound_raw_file(rel) || raise "missing raw").to_slice.should eq(raw.to_slice)
            (store.read_inbound_raw_file_for(event_id) || raise "missing raw").to_slice.should eq(raw.to_slice)
            {% if flag?(:unix) %}
              File.info(dir / "inbound_raw").permissions.value.to_i.should eq(0o700)
              File.info(target).permissions.value.to_i.should eq(0o600)
            {% end %}
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "Store 路径校验拒绝绝对路径、盘符、上跳与非 inbound_raw 目录" do
          dir = InboundRawStoreSpecHelper.dir("paths")
          store = Store.new(dir / "sebas.db")
          begin
            outside = dir / "outside.txt"
            File.write(outside, "do not read")
            store.write_inbound_raw_file("evt-safe", "safe")
            bad_paths = [
              "../outside.txt",
              "inbound_raw/../outside.txt",
              "inbound_raw/../../outside.txt",
              outside.to_s,
              "sessions/x.jsonl",
              "inbound_raw/",
              "inbound_raw//x.eml",
              "inbound_raw/C:/x.eml",
            ]
            bad_paths.each do |bad|
              expect_raises(StoreError) { store.read_inbound_raw_file(bad) }
            end
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "索引记录：无原件不建行、字段回读/幂等/会话过滤/顺序/删除" do
          dir = InboundRawStoreSpecHelper.dir("index")
          store = Store.new(dir / "sebas.db")
          begin
            missing = "evt-no-file"
            store.record_inbound_raw(missing, "sess-a", "email", "acc", "a@example.com").should be_false
            store.inbound_raw?(missing).should be_nil
            store.inbound_raw_count.should eq(0)

            raw1 = "From: a@example.com\r\nSubject: first\r\n\r\none\r\n"
            store.write_inbound_raw_file("evt-1", raw1)
            store.record_inbound_raw("evt-1", "sess-a", "email", "acc", "a@example.com",
              "2026-12-25T01:00:00Z").should be_true
            store.record_inbound_raw("evt-1", "sess-a", "email", "acc", "a@example.com",
              "2026-12-25T01:00:00Z").should be_false # 重复 accepted 幂等

            row = store.inbound_raw("evt-1")
            row.event_id.should eq("evt-1")
            row.session_key.should eq("sess-a")
            row.channel_type.should eq("email")
            row.account_id.should eq("acc")
            row.peer.should eq("a@example.com")
            row.bytes.should eq(raw1.bytesize)
            row.sha256.should eq(Digest::SHA256.hexdigest(raw1))
            row.path.should eq(store.inbound_raw_relative_path("evt-1"))
            row.received_at.should eq("2026-12-25T01:00:00Z")
            store.inbound_raw_count.should eq(1)
            expect_raises(StoreError) { store.inbound_raw("missing") }

            store.write_inbound_raw_file("evt-2", "second")
            store.record_inbound_raw("evt-2", "sess-a", "email", "acc", "a@example.com",
              "2026-12-25T02:00:00Z").should be_true
            store.write_inbound_raw_file("evt-3", "third")
            store.record_inbound_raw("evt-3", "sess-b", "email", "acc", "b@example.com",
              "2026-12-25T03:00:00Z").should be_true
            store.inbound_raw_for_session("sess-a").map(&.event_id).should eq(["evt-2", "evt-1"])
            store.inbound_raw_for_session("sess-a", 1).map(&.event_id).should eq(["evt-2"])
            store.inbound_raw_for_session("sess-a", 0).should be_empty
            store.recent_inbound_raw("sess-a").map(&.event_id).should eq(["evt-2", "evt-1"])
            store.inbound_raw_rows("sess-b").map(&.event_id).should eq(["evt-3"])
            expect_raises(StoreError) { store.inbound_raw_for_session("sess-a", -1) }

            store.delete_inbound_raw("evt-3").should be_true
            store.delete_inbound_raw("evt-3").should be_false
            store.inbound_raw?("evt-3").should be_nil
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end

        it "附件解出入口限制在 attachments 目录并净化文件名/权限" do
          dir = InboundRawStoreSpecHelper.dir("attachments")
          store = Store.new(dir / "sebas.db")
          begin
            event_id = "email:test-acc:1:9"
            path, sha = store.write_inbound_raw_attachment(
              event_id, 1, "../../evil\\name.txt", "attachment bytes".to_slice
            )
            sha.should eq(Digest::SHA256.hexdigest("attachment bytes"))
            hash = Digest::SHA256.hexdigest(event_id)
            attachments = dir / "inbound_raw" / hash / "attachments"
            path.parent.should eq(attachments)
            path.basename.to_s.should eq("1-name.txt")
            path.expand.to_s.starts_with?(attachments.expand.to_s).should be_true
            File.read(path).should eq("attachment bytes")
            Dir.children(attachments).should eq(["1-name.txt"])
            {% if flag?(:unix) %}
              File.info(path).permissions.value.to_i.should eq(0o600)
              File.info(attachments).permissions.value.to_i.should eq(0o700)
            {% end %}

            unnamed, _ = store.write_inbound_raw_attachment(event_id, 2, nil, "x".to_slice)
            unnamed.basename.to_s.should eq("2-attachment-2.bin")
            expect_raises(StoreError) { store.write_inbound_raw_attachment(event_id, 0, "x", "x".to_slice) }
          ensure
            store.close
            FileUtils.rm_rf(dir)
          end
        end
      end
    end
  end
end
