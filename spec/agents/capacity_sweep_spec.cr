require "spec"
require "file_utils"
require "json"
require "../../bench/src/capacity_sweep"

private def with_capacity_temp_dir(tag : String, & : Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-capacity-sweep-spec-#{tag}-#{Process.pid}-#{Random.rand(1_000_000)}"]
  FileUtils.rm_rf(dir) if Dir.exists?(dir)
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir) if Dir.exists?(dir)
  end
end

describe Sebas::Bench::Capacity::SweepHarness do
  it "分档独立建库、预热与 open-loop 扫描：严格区分会话数与 execution_concurrency，全指标与对账齐全" do
    with_capacity_temp_dir("multi-tier") do |work_root|
      cfg = Sebas::Bench::Capacity::CapacitySweepConfig.new(
        run_id: "spec-cap-multi",
        scenario_id: "capacity-sweep-v1",
        seed: 42_i64,
        tier_sessions: [1, 10],
        per_session_rate_msg_per_sec: 1.0,
        duration_seconds: 1_i64,
        warmup_seconds: 1_i64,
        execution_concurrency: 2,
        provider_delay_ms: 0_i64,
        rounds_per_tier: 1,
        max_anomaly_reruns: 0
      )

      res = Sebas::Bench::Capacity::SweepHarness.new.run(cfg, work_root)
      res.measured.should be_true
      res.correctness_passed.should be_true
      res.failures.should be_empty
      res.tiers.size.should eq(2)
      res.execution_concurrency.should eq(2)

      # 每档拥有独立隔离 SQLite 目录
      File.exists?(work_root / "tier-s1-a1" / "bench.db").should be_true
      File.exists?(work_root / "tier-s10-a1" / "bench.db").should be_true

      t1, t10 = res.tiers[0], res.tiers[1]
      t1.sessions.should eq(1)
      t1.configured_total_rate_msg_per_sec.should eq(1.0)
      t1.execution_concurrency.should eq(2)
      t1.tier_correctness_passed.should be_true
      t1.max_final_pending_batches.should eq(0)

      t10.sessions.should eq(10)
      t10.configured_total_rate_msg_per_sec.should eq(10.0)
      t10.execution_concurrency.should eq(2)
      t10.tier_correctness_passed.should be_true
      t10.max_final_pending_batches.should eq(0)
      t10.attempts.first.observed_max_concurrency.should be <= 2
      t10.attempts.first.oldest_wait_ms.should_not be_nil
      t10.attempts.first.crosstalk_transcripts.should eq(0)
      t10.attempts.first.ordering_violations.should eq(0)
      t10.attempts.first.rejected_executed_count.should eq(0)

      # highest_tier_latency_ms 与最高档中位 p95 口径一致且单调非降
      hlat = res.highest_tier_latency_ms
      hlat.p95.should eq(t10.median_p95_ms)
      (hlat.p50 || -1.0).should be <= (hlat.p95 || -1.0)
      (hlat.p95 || -1.0).should be <= (hlat.p99 || -1.0)
      (hlat.p99 || -1.0).should be <= (hlat.max || -1.0)

      parsed = JSON.parse(res.to_json)
      parsed["summary"]["correctness_passed"].as_bool.should be_true
      parsed["measurement"]["clock_domain"].as_s.should eq("monotonic_single_process")
    end
  end

  it "热点会话与紧容量拒绝：记录 per-session 拒绝率与非热点会话 p95，被拒事件零落库零执行" do
    with_capacity_temp_dir("hot-reject") do |work_root|
      cfg = Sebas::Bench::Capacity::CapacitySweepConfig.new(
        run_id: "spec-cap-hot",
        tier_sessions: [4],
        per_session_rate_msg_per_sec: 15.0, # 总 60 msg/s，80% 落 sess-0
        duration_seconds: 1_i64,
        warmup_seconds: 0_i64,
        execution_concurrency: 2,
        max_pending_batches: 1_i64,
        distribution: "hot_session",
        provider_delay_ms: 60_i64,
        expect_capacity_rejections: true,
        rounds_per_tier: 1,
        max_anomaly_reruns: 0
      )

      res = Sebas::Bench::Capacity::SweepHarness.new.run(cfg, work_root)
      res.correctness_passed.should be_true
      tier = res.tiers.first
      att = tier.attempts.first
      att.rejected.should be > 0
      att.rejection_rate.should be > 0.0
      att.per_session_max_rejection_rate.should be > 0.0
      att.rejected_executed_count.should eq(0)
      att.final_pending_batches.should eq(0)
      att.crosstalk_transcripts.should eq(0)
      att.hotspot_other_sessions_p95_ms.should_not be_nil
      res.inflection_note.should contain("single tier only")
    end
  end

  it "异常档重跑并全量披露（绝不挑选最佳值），任一轮正确性失败必使整档与整次扫描失败" do
    with_capacity_temp_dir("anomaly-rerun") do |work_root|
      cfg = Sebas::Bench::Capacity::CapacitySweepConfig.new(
        run_id: "spec-cap-anomaly",
        tier_sessions: [2],
        per_session_rate_msg_per_sec: 2.0,
        duration_seconds: 1_i64,
        warmup_seconds: 0_i64,
        execution_concurrency: 2,
        provider_delay_ms: 0_i64,
        rounds_per_tier: 1,
        max_anomaly_reruns: 1
      )

      # 仅在第 1 轮篡改跨会话串扰：触发异常重跑第 2 轮（正常通过），
      # 必须保留全部 2 轮记录且因第 1 轮失败使整档与总结果仍为 false（绝不挑选最佳值掩盖失败）
      res = Sebas::Bench::Capacity::SweepHarness.new.run(
        cfg, work_root,
        ->(_sessions : Int32, attempt_idx : Int32, store : Sebas::Platform::Store::Store, _reg : Sebas::Sessions::Scheduling::Registry) {
          if attempt_idx == 1
            s0 = Sebas::Agents.session_key("bench", "acc0", "local", "sess-0")
            store.append_transcript(s0, "assistant", "forged crosstalk sess1:evt999")
          end
          nil
        }
      )

      tier = res.tiers.first
      tier.anomaly_detected.should be_true
      tier.anomaly_reasons.should contain("correctness_failed")
      tier.attempts.size.should eq(2)
      tier.attempts[0].correctness_passed.should be_false
      tier.attempts[0].crosstalk_transcripts.should eq(1)
      tier.attempts[1].is_anomaly_rerun.should be_true
      tier.attempts[1].correctness_passed.should be_true
      # 重跑通过绝不覆盖历史正确性失败
      tier.tier_correctness_passed.should be_false
      res.correctness_passed.should be_false
      res.failures.map(&.code).should contain("crosstalk_transcript")
    end
  end

  it "配置校验拒绝非法 run_id、重复档位与非法参数" do
    expect_raises(ArgumentError, /run_id/) do
      Sebas::Bench::Capacity::CapacitySweepConfig.new(run_id: "../bad").validate!
    end
    expect_raises(ArgumentError, /重复档位/) do
      Sebas::Bench::Capacity::CapacitySweepConfig.new(run_id: "dup-tiers", tier_sessions: [1, 10, 10]).validate!
    end
    expect_raises(ArgumentError, /distribution/) do
      Sebas::Bench::Capacity::CapacitySweepConfig.new(run_id: "bad-dist", distribution: "uniform").validate!
    end
  end
end
