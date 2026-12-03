require "spec"
require "file_utils"
require "json"
require "../../src/agents/e2e_harness"

private def with_e2e_temp_db(tag : String, & : Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-e2e-harness-spec-#{tag}-#{Process.pid}-#{Random.rand(1_000_000)}"]
  FileUtils.rm_rf(dir) if Dir.exists?(dir)
  Dir.mkdir_p(dir)
  begin
    yield dir / "bench.db"
  ensure
    FileUtils.rm_rf(dir) if Dir.exists?(dir)
  end
end

describe Sebas::Agents::E2EHarness do
  it "零延迟 burst 对照组：真实 Scheduler/Pool/AgentRuntime/FakeProvider/Store 全链路保序、零串扰、副作用与重投探测对账通过" do
    with_e2e_temp_db("burst-zero") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-e2e-burst-zero",
        scenario_id: "e2e-burst-v1",
        mode: "burst",
        seed: 42_i64,
        sessions: 4,
        active_sessions: 4,
        burst_size: 24,
        injection_window_ms: 0_i64,
        distribution: "uniform_burst",
        message_bytes: 128,
        pool_max_concurrency: 2,
        pool_session_queue_capacity: 16,
        provider_delay_ms: 0_i64,
        failure_every: nil,
        duplicate_probe_count: 4
      )

      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path)

      res.measured.should be_true
      res.correctness_passed.should be_true
      res.failures.should be_empty
      res.admitted.should eq(24)
      res.completed.should eq(24)
      res.failed.should eq(0)
      res.rejected.should eq(0)
      res.duplicates.should eq(4)
      res.errors.should eq(0)

      res.provider_profile.zero_delay_control.should be_true
      res.provider_profile.provider_delay_ms.should eq(0)
      res.provider_profile.controlled_failure_supported.should be_true
      res.provider_profile.provider_calls_total.should eq(24)

      res.pool.concurrency_within_limit.should be_true
      res.pool.observed_max_concurrency.should be >= 1
      res.pool.observed_max_concurrency.should be <= 2
      # B1 回归：零延迟突发对照组也必须是真 open-loop（产生在途积压与队列深度，非逐条锁步闭环）
      res.in_flight_at_inject_end.should be > 0
      res.pool.deepest_queue_depth.should be > 1
      res.drain_time_ms.should be > 0.0

      recon = res.reconciliation
      recon.passed.should be_true
      recon.db_inputs_total.should eq(24)
      recon.db_inputs_done.should eq(24)
      recon.db_inputs_failed.should eq(0)
      recon.db_batches_total.should eq(24)
      recon.db_batches_done.should eq(24)
      recon.db_batches_failed.should eq(0)
      recon.db_batches_running.should eq(0)
      recon.db_batches_pending.should eq(0)
      recon.db_batches_with_stage_clocks.should eq(24)
      recon.db_transcripts_total.should eq(48)
      recon.provider_calls_total.should eq(24)
      recon.ordering_violations.should eq(0)
      recon.crosstalk_transcripts.should eq(0)
      recon.cross_session_mismatches.should eq(0)
      recon.orphan_empty_batches.should eq(0)
      recon.duplicate_probes_sent.should eq(4)
      recon.duplicate_probes_matched.should eq(4)

      res.resources.sqlite_total_end_bytes.should be > 0
      if res.resources.rss_start_mb.nil?
        res.resources.rss_missing_reason.should_not be_nil
      end

      # 分位延迟单调非降，且 JSON / JSONL 输出完整可解析
      lat = res.latency_ms
      (lat.p50 || -1.0).should be >= 0.0
      (lat.p50 || 0.0).should be <= (lat.p95 || -1.0)
      (lat.p95 || 0.0).should be <= (lat.p99 || -1.0)
      (lat.p99 || 0.0).should be <= (lat.max || -1.0)

      parsed = JSON.parse(res.to_json)
      parsed["summary"]["correctness_passed"].as_bool.should be_true
      parsed["measurement"]["clock_domain"].as_s.should eq("monotonic_single_process")
      lines = res.events_jsonl.lines
      lines.size.should eq(24)
      JSON.parse(lines.first)["event_id"].as_s.should eq("spec-e2e-burst-zero:evt:0")
    end
  end

  it "固定延迟 burst：Pool max_concurrency 上限可证且 open-loop 注入不随完成速度降载" do
    with_e2e_temp_db("burst-fixed-delay") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-e2e-burst-delay",
        scenario_id: "e2e-burst-delay-v1",
        mode: "burst",
        seed: 7_i64,
        sessions: 6,
        active_sessions: 6,
        burst_size: 12,
        injection_window_ms: 0_i64,
        distribution: "uniform_burst",
        message_bytes: 128,
        pool_max_concurrency: 2,
        pool_session_queue_capacity: 16,
        provider_delay_ms: 40_i64
      )

      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path)

      res.correctness_passed.should be_true
      res.provider_profile.zero_delay_control.should be_false
      res.provider_profile.note.should contain("NOT platform latency")

      # Pool 全局并发上限为 2：6 个会话同时在途时峰值必须到达 2 且绝不超限
      res.pool.max_concurrency_limit.should eq(2)
      res.pool.observed_max_concurrency.should eq(2)
      res.pool.concurrency_within_limit.should be_true

      # open-loop 独立性：12 条 × 40ms / 2 并发 ≈ 240ms 排空，注入不得被拖到串行完成节奏
      res.in_flight_at_inject_end.should be > 0
      res.drain_time_ms.should be >= 100.0
      res.reconciliation.passed.should be_true
      res.reconciliation.ordering_violations.should eq(0)
      res.reconciliation.crosstalk_transcripts.should eq(0)
    end
  end

  it "受控失败 failure_every=4：provider 错误批次合法 settle 为 failed，错误终态与副作用全对账通过" do
    with_e2e_temp_db("controlled-failure") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-e2e-fail",
        scenario_id: "e2e-burst-v1",
        mode: "burst",
        seed: 19_i64,
        sessions: 4,
        active_sessions: 4,
        burst_size: 16,
        pool_max_concurrency: 2,
        provider_delay_ms: 0_i64,
        failure_every: 4
      )

      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path)

      res.correctness_passed.should be_true
      res.failures.should be_empty
      res.admitted.should eq(16)
      res.completed.should eq(12)
      res.failed.should eq(4)
      res.errors.should eq(4)

      recon = res.reconciliation
      recon.passed.should be_true
      recon.expected_controlled_failures.should eq(4)
      recon.provider_error_turns.should eq(4)
      recon.db_inputs_done.should eq(12)
      recon.db_inputs_failed.should eq(4)
      recon.db_batches_done.should eq(12)
      recon.db_batches_failed.should eq(4)
      recon.db_batches_running.should eq(0)
      recon.db_batches_pending.should eq(0)
      recon.db_batches_with_stage_clocks.should eq(16)
      recon.db_transcripts_total.should eq(32)
      recon.provider_calls_total.should eq(16)
    end
  end

  it "持续低频 sustained（含预热）：分别报告输入/完成速率与稳定性窗口，预热不污染测量采样" do
    with_e2e_temp_db("sustained") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-e2e-sustained",
        scenario_id: "e2e-sustained-v1",
        mode: "sustained",
        seed: 99_i64,
        sessions: 4,
        active_sessions: 4,
        sustained_rate_msg_per_sec: 12.0,
        duration_seconds: 1_i64,
        warmup_messages: 4,
        distribution: "steady_rate",
        message_bytes: 128,
        pool_max_concurrency: 2,
        provider_delay_ms: 5_i64
      )

      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path)

      res.measured.should be_true
      res.correctness_passed.should be_true
      res.admitted.should eq(12)
      res.completed.should eq(12)
      res.failed.should eq(0)
      res.event_samples.size.should eq(12)
      res.measurement["event_sample_count"].as_i64.should eq(12)

      # 预热 4 条已全部在测量窗外落库并排空，对账覆盖全库 16 条
      res.reconciliation.passed.should be_true
      res.reconciliation.warmup_admitted.should eq(4)
      res.reconciliation.db_inputs_total.should eq(16)
      res.reconciliation.db_batches_total.should eq(16)
      res.reconciliation.db_transcripts_total.should eq(32)

      # 分别报告配置输入速率、观测输入速率、观测完成速率与窗口稳定性
      rates = res.sustained_rates
      rates["configured_in_msg_per_sec"].as_f.should eq(12.0)
      rates["observed_in_msg_per_sec"].as_f.should be > 0.0
      rates["observed_out_msg_per_sec"].as_f.should be > 0.0
      rates["completion_ratio"].as_f.should eq(1.0)
      rates["final_window_backlog"].as_i64.should eq(0)
      rates["warmup_messages_drained"].as_i64.should eq(4)

      res.sustained_windows.should_not be_empty
      res.sustained_windows.sum(&.injected).should eq(12)
      res.sustained_windows.sum(&.completed).should eq(12)
    end
  end

  it "持续模式 open-loop 不降载：固定 provider 慢于到达率时输入保持原速率、积压后最终排空" do
    with_e2e_temp_db("sustained-open-loop") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-e2e-openloop",
        scenario_id: "e2e-sustained-v1",
        mode: "sustained",
        seed: 13_i64,
        sessions: 2,
        active_sessions: 2,
        sustained_rate_msg_per_sec: 12.0,
        duration_seconds: 1_i64,
        warmup_messages: 0,
        distribution: "steady_rate",
        message_bytes: 64,
        pool_max_concurrency: 1,
        provider_delay_ms: 120_i64
      )

      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path)

      res.correctness_passed.should be_true
      res.admitted.should eq(12)
      res.completed.should eq(12)
      res.in_flight_at_inject_end.should be > 0
      # 12 msg / 1.0s 注入窗 vs 12 × 120ms = 1440ms 串行执行：输入速率必须明显快于完成速率
      obs_in = res.sustained_rates["observed_in_msg_per_sec"].as_f
      obs_out = res.sustained_rates["observed_out_msg_per_sec"].as_f
      obs_in.should be > obs_out
    end
  end

  it "正确性门槛拦截（负向篡改）：遗留 running 批次或跨会话 transcript 串扰均判 correctness_passed=false" do
    with_e2e_temp_db("tamper-running") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-tamper-run",
        burst_size: 4,
        sessions: 2,
        active_sessions: 2,
        pool_max_concurrency: 2
      )
      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path, ->(store : Sebas::Platform::Store::Store, _reg : Sebas::Sessions::Scheduling::Registry) {
        store.db.exec("UPDATE session_batches SET status = 'running' WHERE rowid = (SELECT MAX(rowid) FROM session_batches)")
        nil
      })
      res.correctness_passed.should be_false
      res.reconciliation.passed.should be_false
      res.failures.map(&.code).should contain("lingering_running_batches")
    end

    with_e2e_temp_db("tamper-crosstalk") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-tamper-xtalk",
        burst_size: 4,
        sessions: 2,
        active_sessions: 2,
        pool_max_concurrency: 2
      )
      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path, ->(store : Sebas::Platform::Store::Store, _reg : Sebas::Sessions::Scheduling::Registry) {
        s0 = Sebas::Agents.session_key("bench", "acc0", "local", "sess-0")
        store.append_transcript(s0, "assistant", "forged cross-talk marker sess1:evt999")
        nil
      })
      res.correctness_passed.should be_false
      res.reconciliation.passed.should be_false
      res.reconciliation.crosstalk_transcripts.should eq(1)
      res.failures.map(&.code).should contain("crosstalk_transcript")
    end

    # M1 回归：向非活跃会话（active_sessions < sessions）写入 transcript 同样必须判串扰
    with_e2e_temp_db("tamper-inactive-session") do |db_path|
      cfg = Sebas::Agents::E2EConfig.new(
        run_id: "spec-tamper-inactive",
        burst_size: 4,
        sessions: 4,
        active_sessions: 2,
        pool_max_concurrency: 2
      )
      harness = Sebas::Agents::E2EHarness.new
      res = harness.run(cfg, db_path, ->(store : Sebas::Platform::Store::Store, _reg : Sebas::Sessions::Scheduling::Registry) {
        inactive_key = Sebas::Agents.session_key("bench", "acc0", "local", "sess-3")
        store.append_transcript(inactive_key, "assistant", "stray write to inactive session")
        nil
      })
      res.correctness_passed.should be_false
      res.reconciliation.passed.should be_false
      res.reconciliation.crosstalk_transcripts.should eq(1)
      res.failures.map(&.code).should contain("crosstalk_transcript")
    end
  end

  it "配置边界校验与安全护栏：拒绝非法参数、路径穿越 run_id，且 E2EHarness#run 不误删父目录无关文件" do
    harness = Sebas::Agents::E2EHarness.new
    expect_raises(ArgumentError, /run_id/) do
      Sebas::Agents::E2EConfig.new(run_id: "../escape").validate!
    end
    expect_raises(ArgumentError, /run_id/) do
      Sebas::Agents::E2EConfig.new(run_id: "a/b").validate!
    end
    expect_raises(ArgumentError, /mode/) do
      Sebas::Agents::E2EConfig.new(run_id: "bad-mode", mode: "unknown").validate!
    end
    expect_raises(ArgumentError, /failure_every/) do
      Sebas::Agents::E2EConfig.new(run_id: "bad-fail", failure_every: 0).validate!
    end
    expect_raises(ArgumentError, /active_sessions/) do
      Sebas::Agents::E2EConfig.new(run_id: "bad-sess", sessions: 2, active_sessions: 5).validate!
    end

    with_e2e_temp_db("preserve-siblings") do |db_path|
      sibling = db_path.parent / "keep-me.txt"
      File.write(sibling, "precious")
      cfg = Sebas::Agents::E2EConfig.new(run_id: "spec-preserve", burst_size: 2, sessions: 2, active_sessions: 2)
      harness.run(cfg, db_path).correctness_passed.should be_true
      File.exists?(sibling).should be_true
      File.read(sibling).should eq("precious")
      # 二次复用同一路径（bench.db 已存在）同样保留无关同级文件
      harness.run(cfg, db_path).correctness_passed.should be_true
      File.exists?(sibling).should be_true
    end
  end
end
