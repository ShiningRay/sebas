require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"

# #410（M6.7-WP1）存量回填：v10 迁移的补行 + 补归档两段。
# 用裸连接把库停在 v9，灌入「旧代码留下的」fork 成员任务/期望/会话行，
# 再跑最新迁移，按提案 §3.6 的 C1/C2/C3 口径断言。
def backfill_db(name : String) : ::DB::Database
  dir = Path[Dir.tempdir, "sebas-fork-backfill-spec", name]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  ::DB.open("sqlite3:#{(dir / "sebas.db").to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1")
end

def backfill_task(db, id : String, parent_id : String?, kind : String, updated_at : String) : Nil
  db.exec(
    "INSERT INTO tasks (id, parent_id, kind, status, phase, restart_count, created_at, updated_at) " \
    "VALUES (?, ?, ?, 'done', 0, 0, ?, ?)", id, parent_id, kind, updated_at, updated_at)
end

def backfill_expectation(db, fork_id : String, parent_session : String,
                         members : Array(String), updated_at : String) : Nil
  db.exec(
    "INSERT INTO expectations (id, members_final, fork_id, parent_task_id, parent_session, mode, " \
    "deadline, members, settled_count, status, created_at, updated_at) " \
    "VALUES (?, 1, ?, 'legacy-parent', ?, 'allSettled', ?, ?, ?, 'settled', ?, ?)",
    "exp:#{fork_id}", fork_id, parent_session, updated_at, members.to_json,
    members.size.to_i64, updated_at, updated_at)
end

def backfill_session(db, session_key : String, fork_id : String, status : String, at : String) : Nil
  db.exec(
    "INSERT INTO sessions (session_key, agent_id, kind, fork_id, status, last_active_at, created_at) " \
    "VALUES (?, 'main', 'fork_child', ?, ?, ?, ?)", session_key, fork_id, status, at, at)
end

def backfill_scalar(db, sql : String, *args) : Int64
  db.scalar(sql, args: args.to_a).as(Int64)
end

module Sebas
  module Platform
    module Store
      describe "sessions 分身会话存量回填（#410 §3.6）" do
        it "补行 + 补归档：C2=C1 且 C3=0，未提交 Join 的 fork 保持 active" do
          db = backfill_db("counts")
          SchemaMigrator.migrate(db, MIGRATIONS.first(9)).should eq((1..9).to_a)

          parent_session = "agent:main:test-acc:email:legacy@example.com"
          backfill_task(db, "legacy-parent", nil, "fork_parent", "2026-12-01T00:00:00Z")
          # A：已完成 Join（memo 存在）的两个成员；member 2 在旧库里已有 active 行
          %w[fork:aaa10001:1 fork:aaa10001:2].each do |task_id|
            backfill_task(db, task_id, "legacy-parent", "fork_child", "2026-12-01T00:00:01Z")
          end
          backfill_expectation(db, "fork:aaa10001", parent_session,
            %w[fork:aaa10001:1 fork:aaa10001:2], "2026-12-01T00:00:02Z")
          db.exec("INSERT INTO memos (key, value, created_at) VALUES ('join:fork:aaa10001:written', 'settled', '2026-12-01T00:00:03Z')")
          backfill_session(db, "agent:main:internal:fork:fork:aaa10001:2", "fork:aaa10001",
            "active", "2026-12-01T01:00:00Z")
          # B：Join 未提交（无 memo）的一个成员，旧库没有 sessions 行
          backfill_task(db, "fork:bbb20002:1", "legacy-parent", "fork_child", "2026-12-01T00:00:04Z")
          backfill_expectation(db, "fork:bbb20002", parent_session, %w[fork:bbb20002:1], "2026-12-01T00:00:05Z")

          backfill_scalar(db, "SELECT COUNT(*) FROM sessions WHERE kind = 'fork_child'").should eq(1_i64)

          applied = SchemaMigrator.migrate(db)
          applied.should contain(MIGRATIONS.last.version)

          c1 = backfill_scalar(db, "SELECT COUNT(*) FROM tasks WHERE kind = 'fork_child'")
          c2 = backfill_scalar(db, "SELECT COUNT(*) FROM sessions WHERE kind = 'fork_child'")
          c3 = backfill_scalar(db, <<-SQL)
            SELECT COUNT(*) FROM sessions s
             WHERE s.kind = 'fork_child' AND s.status != 'archived'
               AND EXISTS (SELECT 1 FROM memos m WHERE m.key = 'join:' || s.fork_id || ':written')
            SQL
          c1.should eq(3_i64)
          c2.should eq(c1)    # C2_after = C1
          c3.should eq(0_i64) # C3_after = 0

          # 已提交 Join 的分身全部 archived，未提交的保持 active
          db.query_all("SELECT session_key, status FROM sessions WHERE kind = 'fork_child' ORDER BY session_key",
            as: {String, String}).each do |(key, status)|
            if key.includes?("aaa10001")
              status.should eq("archived")
            else
              status.should eq("active")
            end
          end
          # 补行按五段键反推（agent 段 = 父会话键第二段）
          db.query_one("SELECT agent_id FROM sessions WHERE session_key = ?",
            "agent:main:internal:fork:fork:bbb20002:1", as: String).should eq("main")
          # 既有行只改状态，created_at 不被补行覆盖
          db.query_one("SELECT created_at FROM sessions WHERE session_key = ?",
            "agent:main:internal:fork:fork:aaa10001:2", as: String).should eq("2026-12-01T01:00:00Z")
          # fork_id 索引随迁移补建（提案 §10 风险 4）
          backfill_scalar(db, "SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_sessions_fork'").should eq(1_i64)
          db.close
        end

        it "回填幂等：再次迁移不再应用，计数不变" do
          db = backfill_db("idempotent")
          SchemaMigrator.migrate(db, MIGRATIONS.first(9))
          backfill_task(db, "legacy-parent", nil, "fork_parent", "2026-12-01T00:00:00Z")
          backfill_task(db, "fork:ccc30003:1", "legacy-parent", "fork_child", "2026-12-01T00:00:01Z")
          backfill_expectation(db, "fork:ccc30003", "agent:main:test-acc:email:legacy@example.com",
            %w[fork:ccc30003:1], "2026-12-01T00:00:02Z")
          db.exec("INSERT INTO memos (key, value, created_at) VALUES ('join:fork:ccc30003:written', 'settled', '2026-12-01T00:00:03Z')")

          SchemaMigrator.migrate(db).should_not be_empty
          count_once = backfill_scalar(db, "SELECT COUNT(*) FROM sessions WHERE kind = 'fork_child'")
          SchemaMigrator.migrate(db).should eq([] of Int32)
          backfill_scalar(db, "SELECT COUNT(*) FROM sessions WHERE kind = 'fork_child'").should eq(count_once)
          count_once.should eq(1_i64)
          db.close
        end
      end
    end
  end
end
