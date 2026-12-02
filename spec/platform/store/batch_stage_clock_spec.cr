require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/sessions/scheduling/recovery"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def batch_clock_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-batch-clock-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def require_batch_row(store : ::Sebas::Platform::Store::Store, batch_id : String) : ::Sebas::Platform::Store::Store::SessionBatchRow
  store.session_batch(batch_id) || raise "expected session_batch #{batch_id} to exist"
end

def default_clock_policy(mode : String = "debounce") : ::Sebas::Sessions::Scheduling::PolicySnapshot
  ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
    mode, 100_000_i64, 500_000_i64, 20_i64,
    10_000_i64, false, "session", 1_i64, 2_i64, 10_000_i64, false, 300_i64, 16_i64, 30_000_i64
  )
end

def seed_clock_batch(store : ::Sebas::Platform::Store::Store, batch_id : String, event_id : String,
                     session_key : String = "sess-1", seq : Int64 = 1_i64) : Nil
  policy = default_clock_policy
  store.admit_new_batch(
    ::Sebas::Sessions::Scheduling::Batch.new(
      batch_id: batch_id, session_key: session_key,
      status: ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
      policy_snapshot: policy,
      first_seq: seq, last_seq: seq, created_at: "2026-12-02T00:00:00Z",
      sealed_at: nil, seal_reason: nil
    ),
    ::Sebas::Sessions::Scheduling::InputEnvelope.new(
      event_id, session_key, "email", "peer", seq,
      "2026-12-02T00:00:00Z", nil, "hello", policy
    ), 0
  )
end

module Sebas
  module Platform
    module Store
      describe "Sebas::Platform::Store batch stage wall clock (M6.6-WP2 迁移 v8)" do
        it "applies migration v8 with nullable dispatched_at / settled_at columns (新库直达)" do
          store = batch_clock_store("v8-fresh")
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          MIGRATIONS.last.version.should be >= 8
          cols = store.db.query_one(
            "SELECT group_concat(name) FROM pragma_table_info('session_batches') " \
            "WHERE name IN ('dispatched_at', 'settled_at')", as: String
          )
          names = cols.split(",").sort!
          names.should eq(["dispatched_at", "settled_at"])
          store.close
        end

        it "upgrades an existing v7 database to v8 idempotently with zero data loss (旧库升级可重复执行)" do
          dir = Path[Dir.tempdir, "sebas-batch-clock-spec", "v7-upgrade"]
          FileUtils.rm_rf(dir)
          Dir.mkdir_p(dir)
          db_path = dir / "sebas.db"
          uri = "sqlite3:#{db_path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1"
          db = ::DB.open(uri)
          SchemaMigrator.migrate(db, MIGRATIONS.select { |migration| migration.version <= 7 }).should eq([1, 2, 3, 4, 5, 6, 7])
          SchemaMigrator.current_version(db).should eq(7)
          db.exec(
            "INSERT INTO session_batches (batch_id, session_key, status, policy_snapshot, first_seq, " \
            "last_seq, created_at) VALUES ('b-old', 'sess-1', 'done', '{}', 1, 1, '2026-12-01T00:00:00Z')"
          )
          db.close

          store = Store.new(db_path)
          SchemaMigrator.current_version(store.db).should eq(MIGRATIONS.last.version)
          row = require_batch_row(store, "b-old")
          row.status.should eq("done")
          row.dispatched_at.should be_nil
          row.settled_at.should be_nil

          # 连续两次 migrate 第二次 no-op（幂等可重复执行）
          SchemaMigrator.migrate(store.db).should eq([] of Int32)
          store.close

          store2 = Store.new(db_path)
          SchemaMigrator.current_version(store2.db).should eq(MIGRATIONS.last.version)
          store2.close
        end

        it "writes dispatched_at on queued→running and settled_at on running→done within the same UPDATE (无每事件额外写)" do
          store = batch_clock_store("q2r-r2d")
          seed_clock_batch(store, "b-1", "evt-1")

          store.transition_session_batch("b-1",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
          store.transition_session_batch("b-1",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)

          # queued 状态：dispatched_at / settled_at 尚未写
          queued_row = require_batch_row(store, "b-1")
          queued_row.dispatched_at.should be_nil
          queued_row.settled_at.should be_nil

          # queued → running：同一 UPDATE 写 dispatched_at
          ok = store.transition_session_batch("b-1",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
          ok.should be_true
          running_row = require_batch_row(store, "b-1")
          running_row.dispatched_at.should_not be_nil
          running_row.settled_at.should be_nil

          # running → done：同一 UPDATE 写 settled_at（成员迁移一并事务）
          moves = [::Sebas::Platform::Store::Store::MemberMove.new(
            ::Sebas::Sessions::Scheduling::InputStatus::Dispatched,
            ::Sebas::Sessions::Scheduling::InputStatus::Done, nil
          )]
          store.settle_batch("b-1",
            ::Sebas::Sessions::Scheduling::BatchStatus::Running,
            ::Sebas::Sessions::Scheduling::BatchStatus::Done, moves).should be_true
          done_row = require_batch_row(store, "b-1")
          done_row.dispatched_at.should eq(running_row.dispatched_at)
          dispatched = done_row.dispatched_at || raise "expected dispatched_at"
          settled = done_row.settled_at || raise "expected settled_at"

          # settled_at 不得早于 dispatched_at（同语句墙钟单调）
          (Time.parse_rfc3339(settled) >= Time.parse_rfc3339(dispatched)).should be_true
          store.close
        end

        it "clears both stage clocks on running→queued requeue and rewrites dispatched_at (验收：Running→Queued 后 settled_at 为空)" do
          store = batch_clock_store("r2q-clears")
          seed_clock_batch(store, "b-2", "evt-2")

          store.transition_session_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
          store.transition_session_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
          store.transition_session_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)

          moves = [::Sebas::Platform::Store::Store::MemberMove.new(
            ::Sebas::Sessions::Scheduling::InputStatus::Dispatched,
            ::Sebas::Sessions::Scheduling::InputStatus::Batched, nil
          )]
          # 恢复改判 / 交接失败回退：清空 dispatched_at 与 settled_at
          store.settle_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Running,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued, moves).should be_true
          requeued = require_batch_row(store, "b-2")
          requeued.dispatched_at.should be_nil
          requeued.settled_at.should be_nil
          requeued.status.should eq("queued")

          # 重派重写 dispatched_at（attempt 语义：新派发起点）
          store.transition_session_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running).should be_true
          retried = require_batch_row(store, "b-2")
          retried.dispatched_at.should_not be_nil
          retried.settled_at.should be_nil

          # transition_session_batch 的 running→queued 回退同样清空二者
          store.transition_session_batch("b-2",
            ::Sebas::Sessions::Scheduling::BatchStatus::Running,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued).should be_true
          cleared = require_batch_row(store, "b-2")
          cleared.dispatched_at.should be_nil
          cleared.settled_at.should be_nil
          store.close
        end

        it "keeps stage clocks untouched on seal and sealed→queued transitions (不产生执行时刻)" do
          store = batch_clock_store("seal-untouched")
          seed_clock_batch(store, "b-3", "evt-3")
          store.transition_session_batch("b-3",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush").should be_true
          store.transition_session_batch("b-3",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued).should be_true
          row = require_batch_row(store, "b-3")
          row.dispatched_at.should be_nil
          row.settled_at.should be_nil
          store.close
        end

        it "enforces stage clock rules across Recovery.recover_stale paths (恢复扫描遵循阶段墙钟规则)" do
          store = batch_clock_store("recovery-stage-clock")

          # 1) collecting 非空 → sealed → queued：两墙钟均为空
          seed_clock_batch(store, "b-col", "evt-col", "sess-col", 1_i64)

          # 2) running + NotStarted（无 intent）→ 回退 queued，清空 dispatched_at 与 settled_at
          seed_clock_batch(store, "b-requeue", "evt-requeue", "sess-rq", 1_i64)
          store.transition_session_batch("b-requeue",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
          store.transition_session_batch("b-requeue",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
          store.transition_session_batch("b-requeue",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
          require_batch_row(store, "b-requeue").dispatched_at.should_not be_nil

          # 3) running + Completed（成员 intent 全部 done）→ 收敛 done，写 settled_at
          seed_clock_batch(store, "b-done", "evt-done", "sess-done", 1_i64)
          store.transition_session_batch("b-done",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
          store.transition_session_batch("b-done",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
          store.transition_session_batch("b-done",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
          store.record_intent("evt-done", "message", "hello")
          store.finish_intent("evt-done", "done")
          done_dispatched_before = require_batch_row(store, "b-done").dispatched_at

          # 4) running + Started（成员 intent dispatched）→ fail-closed failed，写 settled_at
          seed_clock_batch(store, "b-fail", "evt-fail", "sess-fail", 1_i64)
          store.transition_session_batch("b-fail",
            ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
          store.transition_session_batch("b-fail",
            ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
          store.transition_session_batch("b-fail",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
          store.record_intent("evt-fail", "message", "hello")
          store.finish_intent("evt-fail", "dispatched")
          fail_dispatched_before = require_batch_row(store, "b-fail").dispatched_at

          summary = ::Sebas::Sessions::Scheduling::Recovery.recover_stale(store)
          summary.sealed.should eq(1)
          summary.requeued.should eq(1)
          summary.settled.should eq(1)
          summary.failed.should eq(1)

          col_after = require_batch_row(store, "b-col")
          col_after.status.should eq("queued")
          col_after.dispatched_at.should be_nil
          col_after.settled_at.should be_nil

          rq_after = require_batch_row(store, "b-requeue")
          rq_after.status.should eq("queued")
          rq_after.dispatched_at.should be_nil
          rq_after.settled_at.should be_nil

          done_after = require_batch_row(store, "b-done")
          done_after.status.should eq("done")
          done_after.dispatched_at.should eq(done_dispatched_before)
          done_after.settled_at.should_not be_nil

          fail_after = require_batch_row(store, "b-fail")
          fail_after.status.should eq("failed")
          fail_after.dispatched_at.should eq(fail_dispatched_before)
          fail_after.settled_at.should_not be_nil
          store.close
        end
      end
    end
  end
end
