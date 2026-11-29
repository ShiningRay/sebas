require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
# 直开裸连接（不走 Store）：迁移器行为与失败注入测试用；pool=1 与生产同构。
def raw_db(name : String) : ::DB::Database
  dir = Path[Dir.tempdir, "sebas-schema-spec", name]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  ::DB.open("sqlite3:#{(dir / "sebas.db").to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
end

def migration_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-schema-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

module Sebas
  module Platform
    module Store
      describe "Sebas::Platform::Store::SchemaMigrator" do
        it "takes a fresh database straight to the latest version (新库直达最新)" do
          db = raw_db("fresh")
          applied = SchemaMigrator.migrate(db)
          applied.should eq((1..MIGRATIONS.last.version).to_a)
          SchemaMigrator.current_version(db).should eq(MIGRATIONS.last.version)
          # 基线结构抽查：幂等建表语句与存量列补齐 ALTER 都已生效
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'intents'").should eq(1)
          db.scalar("SELECT COUNT(*) FROM expectations").should eq(0)
          db.close
        end

        it "is a no-op on the second consecutive migrate (两次连续 migrate 幂等)" do
          db = raw_db("idempotent")
          SchemaMigrator.migrate(db)
          SchemaMigrator.migrate(db).should eq([] of Int32)
          SchemaMigrator.current_version(db).should eq(MIGRATIONS.last.version)
          db.close
        end

        it "keeps user_version stable when the store reopens (重启不重放已提交迁移)" do
          store = migration_store("reopen")
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          path = store.path
          store.close
          reopened = Store.new(path)
          SchemaMigrator.current_version(reopened.db).should eq(MIGRATIONS.last.version)
          reopened.close
        end

        it "upgrades a legacy user_version=0 database with zero manual action (存量 v1 库样本升级)" do
          # 旧版形态：建表时还没有 members_final / dispatch_event_id 列，
          # user_version 未写过（=0）——正是旧代码留下的存量库样本
          db = raw_db("legacy-upgrade")
          db.exec(<<-SQL)
            CREATE TABLE expectations (
              id             TEXT PRIMARY KEY,
              fork_id        TEXT NOT NULL,
              parent_task_id TEXT NOT NULL REFERENCES tasks(id),
              parent_session TEXT NOT NULL,
              mode           TEXT NOT NULL,
              deadline       TEXT NOT NULL,
              members        TEXT NOT NULL,
              settled_count  INTEGER NOT NULL DEFAULT 0,
              status         TEXT NOT NULL DEFAULT 'open',
              result         TEXT,
              created_at     TEXT NOT NULL,
              updated_at     TEXT NOT NULL
            )
            SQL
          db.exec(<<-SQL)
            CREATE TABLE session_steers (
              steer_id         TEXT PRIMARY KEY,
              session_key      TEXT NOT NULL,
              target_turn_id   TEXT NOT NULL,
              target_generation INTEGER NOT NULL,
              payload          TEXT NOT NULL,
              status           TEXT NOT NULL DEFAULT 'accepted',
              reason           TEXT,
              created_at       TEXT NOT NULL,
              updated_at       TEXT NOT NULL
            )
            SQL
          db.exec("INSERT INTO expectations (id, fork_id, parent_task_id, parent_session, mode, deadline, members, created_at, updated_at) " \
                  "VALUES ('exp-1', 'fork-1', 'task-1', 'sess-1', 'all', '2026-01-01T00:00:00Z', '[]', " \
                  "'2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')")
          db.close
          # 同一路径经 Store 打开：CREATE IF NOT EXISTS no-op、ALTER 真正补列、版本前推
          store = Store.new(Path[Dir.tempdir, "sebas-schema-spec", "legacy-upgrade", "sebas.db"])
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          # 既有数据保留，且新列可查询（列不存在这里会抛 no such column）
          store.db.scalar("SELECT COUNT(*) FROM expectations WHERE members_final = 0").should eq(1)
          store.db.query_one?("SELECT dispatch_event_id FROM session_steers LIMIT 1", as: String?).should be_nil
          # 升级后可重跑幂等（不因表已存在/列已补而报错）
          SchemaMigrator.migrate(store.db).should eq([] of Int32)
          store.close
        end

        it "rolls back a failed migration and keeps user_version untouched (半途失败回滚)" do
          db = raw_db("rollback")
          failing = [
            Migration.new(1, ["CREATE TABLE mig_probe_a (id INTEGER PRIMARY KEY)"]),
            Migration.new(2, [
              "CREATE TABLE mig_probe_b (id INTEGER PRIMARY KEY)",
              "INSERT INTO no_such_table_probe VALUES (1)",
            ]),
          ]
          expect_raises(::SQLite3::Exception) { SchemaMigrator.migrate(db, failing) }
          # 前一版本已提交，失败版本整体回滚：b 表不存在、版本号停在 1
          SchemaMigrator.current_version(db).should eq(1)
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'mig_probe_a'").should eq(1)
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'mig_probe_b'").should eq(0)
          # 数据写入同样参与回滚：v3 先插行后撞错，行不得残留
          expect_raises(::SQLite3::Exception) do
            SchemaMigrator.migrate(db, [Migration.new(3, [
              "INSERT INTO mig_probe_a (id) VALUES (1)",
              "INSERT INTO no_such_table_probe VALUES (1)",
            ])])
          end
          db.scalar("SELECT COUNT(*) FROM mig_probe_a").should eq(0)
          SchemaMigrator.current_version(db).should eq(1)
          db.close
        end

        it "reverts a user_version write when the surrounding transaction rolls back (版本号与结构变更同事务原子)" do
          # 契约 §6.2 的核心保证依赖「PRAGMA user_version 写入参与事务」——
          # 若版本号脱离事务提交，回滚后版本已前进、结构未变，重启即跳过未生效的迁移
          db = raw_db("pragma-rollback")
          begin
            db.transaction do |tx|
              tx.connection.exec("PRAGMA user_version = 7")
              raise StoreError.new("哨兵异常：验证回滚")
            end
          rescue StoreError
          end
          SchemaMigrator.current_version(db).should eq(0)
          db.close
        end

        it "raises on duplicate-column defects outside baseline column ALTERs (#346 review major)" do
          # 非 ALTER TABLE 语句的 duplicate column 是结构缺陷（如 CREATE TABLE
          # 重复列定义），必须照常抛出回滚——吞掉会让版本号照推而结构缺口
          # 永不可修复（后续迁移因版本已跳过不再执行）
          db = raw_db("dup-defect")
          defective = [
            Migration.new(1, ["CREATE TABLE mig_ok (id INTEGER PRIMARY KEY)"]),
            Migration.new(2, [
              "CREATE TABLE mig_bad (id INTEGER, id INTEGER)",
            ]),
          ]
          expect_raises(::SQLite3::Exception, "duplicate column") { SchemaMigrator.migrate(db, defective) }
          SchemaMigrator.current_version(db).should eq(1)
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name = 'mig_ok'").should eq(1)
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name = 'mig_bad'").should eq(0)
          # v1 成功后补的同缺陷用例（版本 >1 时同样严格）
          expect_raises(::SQLite3::Exception, "duplicate column") do
            SchemaMigrator.migrate(db, [Migration.new(2, [
              "CREATE TABLE mig_bad (id INTEGER, id INTEGER)",
            ])])
          end
          SchemaMigrator.current_version(db).should eq(1)
          db.close
        end

        it "rolls back and releases the transaction when commit itself fails (提交失败显式回滚)" do
          # crystal-db 把 commit 放在 ensure——提交异常不经其 rescue 回滚分支。
          # 本迁移器显式管理事务：COMMIT 失败（以延迟外键在提交期违约确定性注入，
          # 不依赖锁时序）必须回滚且连接无残留事务，否则后续语句会在未决事务里
          # 执行、同连接读到未提交版本号，重试迁移可能被错误跳过
          db = raw_db("commit-fk")
          # SQLite 外键默认 OFF：先在连接上开启，延迟外键违约才会推迟到 COMMIT 期暴露
          db.exec("PRAGMA foreign_keys = ON")
          deferred_fk = [
            Migration.new(1, [
              "CREATE TABLE parent_p (id INTEGER PRIMARY KEY)",
              "CREATE TABLE child_c (id INTEGER, ref INTEGER REFERENCES parent_p(id) DEFERRABLE INITIALLY DEFERRED)",
              "INSERT INTO child_c (id, ref) VALUES (1, 99)",
            ]),
          ]
          # DEFERRABLE INITIALLY DEFERRED 语义（SQLite 文档）：语句期不检查、
          # COMMIT 期统一检查——失败点在提交而非语句（语句期失败另有独立用例）
          expect_raises(::SQLite3::Exception, "FOREIGN KEY") { SchemaMigrator.migrate(db, deferred_fk) }
          SchemaMigrator.current_version(db).should eq(0)
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('parent_p', 'child_c')").should eq(0)
          # 连接残留事务探针：存在未决事务时 BEGIN IMMEDIATE 会报 within a transaction
          db.exec("BEGIN IMMEDIATE")
          db.exec("ROLLBACK")
          db.close
        end

        it "rejects duplicate or descending versions fail-closed (计划错误不静默兜底)" do
          db = raw_db("validate")
          expect_raises(StoreError, "严格升序且唯一") do
            SchemaMigrator.migrate(db, [
              Migration.new(2, ["CREATE TABLE mig_v2 (id INTEGER)"]),
              Migration.new(1, ["CREATE TABLE mig_v1 (id INTEGER)"]),
            ])
          end
          expect_raises(StoreError) do
            SchemaMigrator.migrate(db, [
              Migration.new(1, ["CREATE TABLE mig_dup (id INTEGER)"]),
              Migration.new(1, ["CREATE TABLE mig_dup2 (id INTEGER)"]),
            ])
          end
          # 校验先于任何写入：两张表都未建
          db.scalar("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('mig_v1', 'mig_v2', 'mig_dup', 'mig_dup2')").should eq(0)
          db.close
        end
      end
    end
  end
end
