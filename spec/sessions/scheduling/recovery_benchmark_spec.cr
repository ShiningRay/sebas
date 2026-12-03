require "spec"
require "file_utils"
require "json"
require "../../../bench/src/recovery_harness"

private def with_recovery_temp_dir(tag : String, & : Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-recovery-bench-spec-#{tag}-#{Process.pid}-#{Random.rand(1_000_000)}"]
  FileUtils.rm_rf(dir) if Dir.exists?(dir)
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir) if Dir.exists?(dir)
  end
end

describe Sebas::Bench::Recovery::Harness do
  it "可复现崩溃点与全量恢复对账：未完成项恰重派一次，已完成副作用与未知态均不违规重发，零重复成员/游离批/错误 settled_at" do
    with_recovery_temp_dir("full-reconcile") do |work_dir|
      cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-rec-full",
        scenario_id: "recovery-v1",
        tier: "small",
        seed: 42_i64,
        sessions: 4,
        active_sessions: 4,
        pool_max_concurrency: 2,
        completed_history_batches: 10,
        unfinished_queued_batches: 8,
        unfinished_collecting_batches: 3,
        running_not_started_batches: 3,
        running_completed_lost_cb_batches: 2,
        running_started_dispatched_batches: 4, # 2 已发送(memo=done) + 2 未知态(memo=intent)
        unfinished_tasks: 6,
        message_bytes: 128,
        crash_mode: "simulated_reopen"
      )

      harness = Sebas::Bench::Recovery::Harness.new
      res = harness.run_simulated_reopen(cfg, work_dir)

      res.measured.should be_true
      res.correctness_passed.should be_true
      res.failures.should be_empty
      res.unfinished_batches_input.should eq(20)
      res.completed_history_input.should eq(10)
      res.redispatched_completed.should eq(14) # 8 queued + 3 collecting + 3 running_not_started
      res.fail_closed_batches.should eq(4)

      recon = res.reconciliation
      recon.passed.should be_true
      recon.stale_sealed.should eq(3)
      recon.stale_requeued.should eq(3)
      recon.stale_settled.should eq(2)
      recon.stale_failed.should eq(4)
      recon.requeue_clock_clear_violations.should eq(0)
      recon.collecting_clock_violations.should eq(0)
      recon.db_batches_total.should eq(30)
      recon.db_batches_done.should eq(26)  # 10 history + 14 redispatched + 2 lost_cb
      recon.db_batches_failed.should eq(4) # 4 dispatched fail-closed
      recon.db_batches_running.should eq(0)
      recon.db_batches_pending.should eq(0)
      recon.duplicate_member_rows.should eq(0)
      recon.orphan_empty_batches.should eq(0)
      recon.cross_session_mismatches.should eq(0)
      recon.wrong_settled_at_batches.should eq(0)
      recon.mutated_history_settled_at.should eq(0)
      recon.tasks_done_total.should eq(6)
      recon.tasks_lingering_unfinished.should eq(0)

      # 幂等契约区分允许重派 vs 禁止重复副作用
      se = recon.side_effects
      se.allowed_redispatches_expected.should eq(14)
      se.allowed_redispatches_executed.should eq(14)
      se.interrupted_tasks_expected.should eq(6)
      se.interrupted_tasks_resumed.should eq(6)
      se.memo_short_circuited_replays.should eq(2) # 2 个 dispatched+done 经 memo 短路零重发
      se.fail_closed_unknown_sends.should eq(2)    # 2 个 dispatched+intent 未知态 fail-closed 零盲发
      se.pre_crash_deliveries_total.should eq(14)  # 10 history + 2 lost_cb + 2 dispatched+done
      se.post_recovery_deliveries_total.should eq(14)
      se.completed_history_replayed.should eq(0)
      se.lost_cb_replayed.should eq(0)
      se.forbidden_duplicate_deliveries.should eq(0)
      se.forbidden_unknown_send_deliveries.should eq(0)

      res.phases.total_recovery_ms.should be >= 0.0
      res.resources.sqlite_total_end_bytes.should be > 0
      parsed = JSON.parse(res.to_json)
      parsed["summary"]["correctness_passed"].as_bool.should be_true
      parsed["measurement"]["clock_domain"].as_s.should eq("monotonic_single_process")
      res.event_samples.size.should eq(14)
      res.event_samples.all? { |sample| !sample.session_key.empty? }.should be_true
    end
  end

  it "不同未完成历史量档位可比较：small 与 medium 均正确收敛且恢复事件规模准确反映输入量" do
    with_recovery_temp_dir("scale-compare") do |base_dir|
      harness = Sebas::Bench::Recovery::Harness.new
      small_cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-scale-small", tier: "small",
        completed_history_batches: 5, unfinished_queued_batches: 6,
        unfinished_collecting_batches: 2, running_not_started_batches: 2,
        running_completed_lost_cb_batches: 1, running_started_dispatched_batches: 2,
        unfinished_tasks: 4, crash_mode: "simulated_reopen"
      )
      medium_cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-scale-medium", tier: "medium",
        completed_history_batches: 20, unfinished_queued_batches: 24,
        unfinished_collecting_batches: 4, running_not_started_batches: 4,
        running_completed_lost_cb_batches: 2, running_started_dispatched_batches: 4,
        unfinished_tasks: 12, crash_mode: "simulated_reopen"
      )

      small_res = harness.run_simulated_reopen(small_cfg, base_dir / "small")
      medium_res = harness.run_simulated_reopen(medium_cfg, base_dir / "medium")

      small_res.correctness_passed.should be_true
      medium_res.correctness_passed.should be_true
      small_res.unfinished_batches_input.should eq(13)
      medium_res.unfinished_batches_input.should eq(38)
      small_res.reconciliation.db_batches_total.should eq(18)
      medium_res.reconciliation.db_batches_total.should eq(58)
      medium_res.redispatched_completed.should be > small_res.redispatched_completed
    end
  end

  it "性能通过绝不掩盖正确性失败（负向篡改）：重复外部副作用、历史 settled_at 篡改、缺失 settled_at 均判失败" do
    harness = Sebas::Bench::Recovery::Harness.new

    # 负向 1：模拟已完成历史事件在恢复期被重复投递
    with_recovery_temp_dir("tamper-dup-side-effect") do |work_dir|
      cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-tamper-dup", completed_history_batches: 2,
        unfinished_queued_batches: 2, unfinished_collecting_batches: 1,
        running_not_started_batches: 1, running_completed_lost_cb_batches: 1,
        running_started_dispatched_batches: 2, unfinished_tasks: 1,
        crash_mode: "simulated_reopen"
      )
      res = harness.run_simulated_reopen(cfg, work_dir, ->(_store : Sebas::Platform::Store::Store, manifest : Sebas::Bench::Recovery::CrashManifest) {
        forged = Sebas::Bench::Recovery::DeliveryEntry.new(manifest.completed_history_events.first, "post_recovery", "forged-dup")
        File.open(work_dir / "deliveries.jsonl", "a") { |io| io.puts(forged.to_json) }
        nil
      })
      res.correctness_passed.should be_false
      res.reconciliation.passed.should be_false
      res.reconciliation.side_effects.completed_history_replayed.should eq(1)
      res.failures.map(&.code).should contain("completed_history_replayed")
      res.failures.map(&.code).should contain("duplicate_external_side_effect")
    end

    # 负向 2：模拟历史批次 settled_at 被篡改 + 某终态批次清空 settled_at
    with_recovery_temp_dir("tamper-settled-at") do |work_dir|
      cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-tamper-clock", completed_history_batches: 2,
        unfinished_queued_batches: 2, unfinished_collecting_batches: 0,
        running_not_started_batches: 0, running_completed_lost_cb_batches: 0,
        running_started_dispatched_batches: 0, unfinished_tasks: 1,
        crash_mode: "simulated_reopen"
      )
      res = harness.run_simulated_reopen(cfg, work_dir, ->(store : Sebas::Platform::Store::Store, manifest : Sebas::Bench::Recovery::CrashManifest) {
        hist_bid = manifest.completed_history_batches.keys.first
        store.db.exec("UPDATE session_batches SET settled_at = '1999-01-01T00:00:00Z' WHERE batch_id = ?", hist_bid)
        q_bid = manifest.queued_batches.first
        store.db.exec("UPDATE session_batches SET settled_at = NULL WHERE batch_id = ?", q_bid)
        nil
      })
      res.correctness_passed.should be_false
      res.reconciliation.mutated_history_settled_at.should eq(1)
      res.reconciliation.wrong_settled_at_batches.should eq(1)
      res.failures.map(&.code).should contain("mutated_history_settled_at")
      res.failures.map(&.code).should contain("wrong_settled_at")
    end
  end

  it "安全护栏与配置校验：拒绝路径穿越 run_id、非正未完成量，且 seed 不误删工作目录无关文件" do
    expect_raises(ArgumentError, /run_id/) do
      Sebas::Bench::Recovery::RecoveryConfig.new(run_id: "../escape").validate!
    end
    expect_raises(ArgumentError, /未完成批次总量/) do
      Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "zero-unfinished",
        unfinished_queued_batches: 0, unfinished_collecting_batches: 0,
        running_not_started_batches: 0, running_completed_lost_cb_batches: 0,
        running_started_dispatched_batches: 0
      ).validate!
    end

    with_recovery_temp_dir("preserve-siblings") do |work_dir|
      sibling = work_dir / "keep.txt"
      File.write(sibling, "untouched")
      cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
        run_id: "spec-keep", completed_history_batches: 1,
        unfinished_queued_batches: 1, unfinished_collecting_batches: 0,
        running_not_started_batches: 0, running_completed_lost_cb_batches: 0,
        running_started_dispatched_batches: 0, unfinished_tasks: 1,
        crash_mode: "simulated_reopen"
      )
      Sebas::Bench::Recovery::Harness.new.run_simulated_reopen(cfg, work_dir).correctness_passed.should be_true
      File.exists?(sibling).should be_true
      File.read(sibling).should eq("untouched")
    end
  end
end
