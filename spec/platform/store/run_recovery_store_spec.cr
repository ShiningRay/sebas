require "spec"
require "file_utils"
require "db"
require "sqlite3"
require "../../../src/platform/store/store"
require "../../../src/platform/store/schema_migrations"
require "../../../src/orchestration/scheduler/persistent_scheduler"

# 恢复记录仓储 spec（M10-WP2 #830）：v19 迁移、确定性身份、活动冲突
# fail-closed、并发 claim 恰一胜出、重启读回、wake 调度器隔离。
def rec_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-run-rec-store-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "store.db", dir / "sessions")
end

def rec_payload(run_id = "run:wf1:evt1", action_id = "a1") : ::Sebas::Platform::Store::RunRecoveryPayload
  ::Sebas::Platform::Store::RunRecoveryPayload.new(
    original_run_id: run_id, action_id: action_id, tool: "rr.effect",
    replay: "safe", idempotent: true, checkpoint: nil,
    error_code: "tool_timeout", error_category: "transient",
    attempts: 1, deadline_at: "2026-12-19T14:00:00Z",
    failed_at: "2026-12-19T12:00:00Z")
end

describe "恢复记录仓储（M10-WP2）" do
  describe "schema v19（occurrences 扩展，Q1 不新建表）" do
    it "新库直达 v19：恢复态可写入，payload 约束生效" do
      store = rec_store("v19-fresh")
      ::Sebas::Platform::Store::SchemaMigrator.current_version(store.db).should be >= 19
      result = store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      result.should eq(:created)
      id, _slot = store.run_recovery_identity("run:wf1:evt1", "a1")
      row = store.run_recovery(id).should_not be_nil
      row.state.should eq("retry_wait")
      store.close
    end

    it "存量库升级：v18 时代的 wake 行原样保留，v19 后新增列就位" do
      dir = Path[Dir.tempdir, "sebas-run-rec-store-spec", "v18-upgrade"]
      FileUtils.rm_rf(dir)
      Dir.mkdir_p(dir)
      db_path = dir / "store.db"
      ::DB.open("sqlite3:#{db_path.to_s.gsub('\\', "/")}?initial_pool_size=1&max_pool_size=1") do |db|
        # 只应用到 v18（v19 之前）：旧 occurrences 形状 + 一条 wake 记录
        ::Sebas::Platform::Store::SchemaMigrator.migrate(db, ::Sebas::Platform::Store::MIGRATIONS[0, 18])
        db.exec(
          "INSERT INTO wake_schedules (id, kind, spec, enabled, catch_up_policy, created_at) " \
          "VALUES ('sched-1', 'once', '{}', 1, 'skip', '2026-12-01T00:00:00Z')"
        )
        db.exec(
          "INSERT INTO occurrences (id, schedule_id, slot, due_at, state, created_at) " \
          "VALUES ('occ-1', 'sched-1', 'slot-1', '2026-12-02T00:00:00Z', 'pending', '2026-12-01T00:00:00Z')"
        )
      end
      store = ::Sebas::Platform::Store::Store.new(db_path, dir / "sessions")
      # v19 应已应用且存量行原样拷贝（state/due_at 不变、payload 为 NULL）
      occ = store.occurrence("occ-1")
      occ.state.should eq("pending")
      occ.due_at.should eq("2026-12-02T00:00:00Z")
      # 新能力可用：恢复记录创建成功
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z").should eq(:created)
      store.close
    end
  end

  describe "确定性身份与活动冲突（§5 一活动记录）" do
    it "同一原 Run + action 恒得同一 id/slot；不同 action 不同" do
      store = rec_store("identity")
      id1, slot1 = store.run_recovery_identity("run:wf1:evt1", "a1")
      id2, slot2 = store.run_recovery_identity("run:wf1:evt1", "a1")
      id3, _ = store.run_recovery_identity("run:wf1:evt1", "a2")
      id1.should eq(id2)
      slot1.should eq(slot2)
      id1.should_not eq(id3)
      store.close
    end

    it "同身份第二次建 :active（fail-closed 不覆盖）；换 action 可建" do
      store = rec_store("active-conflict")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z").should eq(:created)
      store.create_run_recovery(rec_payload, "2026-12-19T12:01:00Z").should eq(:active)
      store.create_run_recovery(rec_payload(action_id: "a2"), "2026-12-19T12:00:30Z")
        .should eq(:created)
      store.run_recoveries.size.should eq(2)
      store.close
    end

    it "终态后同因复发可原位复活（:revived，仍只有一条记录）" do
      store = rec_store("revive")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z").should eq(:created)
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      store.transition_run_recovery(id, "retry_wait", "skipped").should be_true
      result = store.create_run_recovery(rec_payload, "2026-12-19T13:00:00Z")
      result.should eq(:revived)
      row = store.run_recovery(id).should_not be_nil
      row.state.should eq("retry_wait")
      row.due_at.should eq("2026-12-19T13:00:00Z")
      store.run_recoveries.size.should eq(1)
      store.close
    end
  end

  describe "原子 claim 与收口（验收：两并发恰一胜出）" do
    it "due 未到不可 claim；到期后两个并发 claim 恰一成功" do
      store = rec_store("claim-race")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      now = ::Time.utc(2026, 12, 19, 12, 0, 0)
      # due 前（12:00:00 < 12:00:30）：不可认领
      store.claim_run_recovery(id, "w1", ::Time::Span.new(seconds: 60), now).should be_false
      won = 0
      done = ::Channel(Nil).new(2)
      due_now = ::Time.utc(2026, 12, 19, 12, 1, 0)
      2.times do |i|
        spawn do
          won += 1 if store.claim_run_recovery(
                        id, "w#{i}", ::Time::Span.new(seconds: 60), due_now)
          done.send(nil)
        end
      end
      2.times { done.receive }
      won.should eq(1)
      row = store.run_recovery(id).should_not be_nil
      row.state.should eq("claimed")
      row.claimed_by.should_not be_nil
      store.close
    end

    it "claim 租约过期可回收（崩溃恢复口径）；收口校验 worker 所有权" do
      store = rec_store("claim-expiry")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      t0 = ::Time.utc(2026, 12, 19, 12, 1, 0)
      store.claim_run_recovery(id, "w1", ::Time::Span.new(seconds: 60), t0).should be_true
      # 未过期他人不可抢
      store.claim_run_recovery(id, "w2", ::Time::Span.new(seconds: 60), t0 + ::Time::Span.new(seconds: 1))
        .should be_false
      # 非 holder 收口被拒
      store.settle_run_recovery(id, "w2", "retry_wait", "2026-12-19T12:02:30Z").should be_false
      # 租约过期后可回收
      late = t0 + ::Time::Span.new(seconds: 61)
      store.claim_run_recovery(id, "w2", ::Time::Span.new(seconds: 60), late).should be_true
      row = store.run_recovery(id).should_not be_nil
      row.claimed_by.should eq("w2")
      store.close
    end

    it "收口：retry_wait 必带 due_at；waiting_user 落 failed_wall；目标态闭集外抛错" do
      store = rec_store("settle")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      t0 = ::Time.utc(2026, 12, 19, 12, 1, 0)
      store.claim_run_recovery(id, "w1", ::Time::Span.new(seconds: 60), t0).should be_true
      expect_raises(::Sebas::Platform::Store::StoreError, "闭集") do
        store.settle_run_recovery(id, "w1", "claimed_too", nil)
      end
      store.settle_run_recovery(id, "w1", "waiting_user", nil, "2026-12-19T12:00:00Z")
        .should be_true
      row = store.run_recovery(id).should_not be_nil
      row.state.should eq("waiting_user")
      row.due_at.should be_nil
      row.original_wall.should eq("2026-12-19T12:00:00Z")
      store.close
    end

    it "到期扫描：retry_wait 到期与 claim 过期都进 due_run_recoveries；等待用户不进" do
      store = rec_store("due-scan")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      store.create_run_recovery(rec_payload(run_id: "run:wf1:evt2", action_id: "a1"),
        "2026-12-19T12:01:00Z")
      id2, _ = store.run_recovery_identity("run:wf1:evt2", "a1")
      t0 = ::Time.utc(2026, 12, 19, 12, 1, 0)
      store.claim_run_recovery(id2, "w1", ::Time::Span.new(seconds: 10), t0)
      due = store.due_run_recoveries("2026-12-19T12:01:11Z") # 过 claim 租约（12:01:10）后
      due.map(&.id).size.should eq(2)                        # 第一条到期 retry_wait + 第二条 claim 过期
      # waiting_user 无自动唤醒，不进扫描
      id1, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      store.claim_run_recovery(id1, "w9", ::Time::Span.new(seconds: 10), ::Time.utc(2026, 12, 19, 12, 2, 0))
      store.settle_run_recovery(id1, "w9", "waiting_user", nil, "2026-12-19T12:00:00Z")
      store.due_run_recoveries("2026-12-19T12:09:00Z").map(&.id).should_not contain(id1)
      store.close
    end
  end

  describe "重启持久读回（验收：重启后持久读回）" do
    it "close 后 reopen，恢复记录与 payload 字段完整" do
      dir = Path[Dir.tempdir, "sebas-run-rec-store-spec", "restart"]
      FileUtils.rm_rf(dir)
      db_path = dir / "store.db"
      store = ::Sebas::Platform::Store::Store.new(db_path, dir / "sessions")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      store.close

      store2 = ::Sebas::Platform::Store::Store.new(db_path, dir / "sessions")
      row = store2.run_recovery(id).should_not be_nil
      row.payload.original_run_id.should eq("run:wf1:evt1")
      row.payload.action_id.should eq("a1")
      row.payload.error_code.should eq("tool_timeout")
      row.payload.error_category.should eq("transient")
      row.payload.replay.should eq("safe")
      row.payload.deadline_at.should eq("2026-12-19T14:00:00Z")
      row.state.should eq("retry_wait")
      store2.close
    end
  end

  describe "wake 调度器隔离（恢复行不可被 wake 误认领/误展开）" do
    it "due_occurrences 与 expand_all 均不见恢复记录与共享 schedule" do
      store = rec_store("isolation")
      store.create_run_recovery(rec_payload, "2026-12-19T12:00:30Z")
      now_s = "2026-12-19T12:09:00Z"
      # 到期扫描（wake 侧）不返回恢复行——enabled=0 JOIN 挡住
      store.due_occurrences(now_s).should be_empty
      # 展开器不枚举 enabled=0 的共享 schedule，也不为其生成行
      ::Sebas::Orchestration::Scheduler.expand_all(store, ::Time.utc(2026, 12, 19, 12, 9, 0))
      store.wake_schedules(enabled_only: true).map(&.id).should_not contain(
        ::Sebas::Platform::Store::RunRecoveryStoreMethods::RECOVERY_SCHEDULE_ID)
      store.due_occurrences(now_s).should be_empty
      # 恢复行本体仍在、状态未被 wake 侧触碰
      id, _ = store.run_recovery_identity("run:wf1:evt1", "a1")
      row = store.run_recovery(id).should_not be_nil
      row.state.should eq("retry_wait")
      store.close
    end
  end

  describe "attempt_runs 谱系（投影次数口径）" do
    it "原 Run + replay 链计入，fork_child 等他类任务不计" do
      store = rec_store("lineage")
      store.create_task("run:wf1:evt1", "run")
      store.complete_task("run:wf1:evt1")
      store.create_task("run:wf1:evt1:replay:1", "run")
      store.fail_task("run:wf1:evt1:replay:1")
      store.create_task("run:wf1:evt1:replay:2", "run")
      store.create_task("fork-child-1", "fork_child")
      runs = store.attempt_runs("run:wf1:evt1")
      runs.size.should eq(3)
      runs.last.id.should eq("run:wf1:evt1:replay:2")
      # 前缀相似但不匹配 :replay: 形状的不计
      store.create_task("run:wf1:evt12", "run")
      store.attempt_runs("run:wf1:evt1").size.should eq(3)
      store.close
    end
  end

  describe "active_run_recovery_for?（M11.4-WP3 #966 回执暂缓判定）" do
    it "四个持久恢复态与 claimed 租约态均视为活动；按原 Run 跨 action 匹配" do
      store = rec_store("active-deferral")
      now = ::Time.utc(2026, 12, 24, 6, 0, 0)
      wall = "2026-12-24T05:00:00Z"
      due = (now + ::Time::Span.new(seconds: 30)).to_rfc3339

      store.create_run_recovery(rec_payload("run:wf1:evt-rw", "a1"), due).should eq(:created)
      store.active_run_recovery_for?("run:wf1:evt-rw").should be_true

      store.create_run_recovery_stateful(rec_payload("run:wf1:evt-wu", "a1"), "waiting_user", nil, wall)
        .should eq(:created)
      store.active_run_recovery_for?("run:wf1:evt-wu").should be_true

      store.create_run_recovery_stateful(rec_payload("run:wf1:evt-rc", "a1"), "reconciling", due, wall)
        .should eq(:created)
      store.active_run_recovery_for?("run:wf1:evt-rc").should be_true

      store.create_run_recovery_stateful(rec_payload("run:wf1:evt-na", "a1"), "needs_attention", nil, wall)
        .should eq(:created)
      store.active_run_recovery_for?("run:wf1:evt-na").should be_true

      store.create_run_recovery(rec_payload("run:wf1:evt-cl", "a1"), now.to_rfc3339).should eq(:created)
      claimed_id, _ = store.run_recovery_identity("run:wf1:evt-cl", "a1")
      store.claim_run_recovery(claimed_id, "w1", ::Time::Span.new(seconds: 60), now).should be_true
      store.active_run_recovery_for?("run:wf1:evt-cl").should be_true

      # 其他原 Run 不受影响；终态（skipped）不再暂缓
      store.active_run_recovery_for?("run:wf1:evt-other").should be_false
      id, _ = store.run_recovery_identity("run:wf1:evt-rw", "a1")
      store.transition_run_recovery(id, "retry_wait", "skipped").should be_true
      store.active_run_recovery_for?("run:wf1:evt-rw").should be_false
      store.close
    end

    it "payload 损坏时 fail-closed 视作存在" do
      store = rec_store("active-corrupt")
      store.db.exec(
        "INSERT INTO occurrences (id, schedule_id, slot, due_at, state, recovery_payload, created_at) " \
        "VALUES ('rec-bad', 'run-recovery', 'slot-bad', '2026-12-24T06:00:00Z', 'retry_wait', '{not-json', '2026-12-24T05:00:00Z')"
      )
      store.active_run_recovery_for?("run:wf1:evt-any").should be_true
      store.close
    end
  end
end
