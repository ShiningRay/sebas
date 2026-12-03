require "spec"
require "file_utils"
require "json"
require "../../../src/sessions/scheduling/admission_burst_harness"

def burst_spec_db(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-admission-burst-spec", name]
  FileUtils.rm_rf(dir)
  dir / "bench.db"
end

def deterministic_step_clock(step_ms : Float64 = 1.0) : (-> Float64)
  now = 0.0
  -> do
    now += step_ms
    now
  end
end

module Sebas
  module Sessions
    module Scheduling
      describe "Sebas::Sessions::Scheduling::AdmissionBurstHarness (M6.6-WP3 持久 admission 突发基线)" do
        it "reproduces identical workload with the same seed, separates generation and admission phases, and reconciles cleanly (验收①③)" do
          cfg1 = BurstConfig.new(
            run_id: "burst-rep-1",
            scenario_id: "admission-burst-v1",
            seed: 42_i64,
            sessions: 6,
            active_sessions: 4,
            burst_size: 40,
            message_bytes: 128,
            injection_window_ms: 0_i64,
            distribution: "uniform_burst",
            duplicate_probe_count: 5
          )
          cfg2 = BurstConfig.new(
            run_id: "burst-rep-2",
            scenario_id: "admission-burst-v1",
            seed: 42_i64,
            sessions: 6,
            active_sessions: 4,
            burst_size: 40,
            message_bytes: 128,
            injection_window_ms: 0_i64,
            distribution: "uniform_burst",
            duplicate_probe_count: 5
          )

          harness1 = AdmissionBurstHarness.new(monotonic_ms: deterministic_step_clock(0.5))
          harness2 = AdmissionBurstHarness.new(monotonic_ms: deterministic_step_clock(0.5))
          res1 = harness1.run(cfg1, burst_spec_db("repro-1"))
          res2 = harness2.run(cfg2, burst_spec_db("repro-2"))

          # 同配置同 seed：会话分布与日程完全可复现
          res1.event_samples.map(&.session_key).should eq(res2.event_samples.map(&.session_key))
          res1.event_samples.map(&.scheduled_offset_ms).should eq(res2.event_samples.map(&.scheduled_offset_ms))

          # 负载生成段与 admission / drain 段分别报告
          res1.generation_duration_ms.should be > 0.0
          res1.admission_duration_ms.should be > 0.0
          res1.drain_time_ms.should be >= 0.0
          res1.measured.should be_true
          res1.correctness_passed.should be_true
          res1.admitted.should eq(40_i64)
          res1.completed.should eq(40_i64)
          res1.rejected.should eq(0_i64)
          res1.duplicates.should eq(5_i64)
          res1.errors.should eq(0_i64)
          res1.failures.should be_empty

          # 分位延迟严格单调非降
          p50 = res1.end_to_end_latency_ms.p50 || raise "expected p50"
          p95 = res1.end_to_end_latency_ms.p95 || raise "expected p95"
          p99 = res1.end_to_end_latency_ms.p99 || raise "expected p99"
          max_v = res1.end_to_end_latency_ms.max || raise "expected max"
          (p50 <= p95 && p95 <= p99 && p99 <= max_v).should be_true

          # 对账断言：输入/批次/成员一致、合法 settle、零遗留 running/pending、阶段墙钟全齐
          rec = res1.reconciliation
          rec.passed.should be_true
          rec.db_inputs_total.should eq(40_i64)
          rec.db_inputs_done.should eq(40_i64)
          rec.db_members_total.should eq(40_i64)
          rec.db_batches_total.should eq(40_i64)
          rec.db_batches_done.should eq(40_i64)
          rec.db_batches_running.should eq(0_i64)
          rec.db_batches_pending.should eq(0_i64)
          rec.db_batches_with_stage_clocks.should eq(40_i64)
          rec.orphan_empty_batches.should eq(0_i64)
          rec.cross_session_mismatches.should eq(0_i64)
          rec.duplicate_probes_sent.should eq(5)
          rec.duplicate_probes_matched.should eq(5)

          # 逐事件 JSONL 合法且每条携带关键单调时钟字段
          lines = res1.events_jsonl.lines
          lines.size.should eq(40)
          first_ev = JSON.parse(lines.first)
          first_ev["run_id"].as_s.should eq("burst-rep-1")
          first_ev["receipt_status"].as_s.should eq("accepted")
          first_ev["end_to_end_ms"].as_f.should be >= 0.0
        end

        it "enforces duplicate idempotency and verifies capacity rejections never execute (验收②)" do
          # 单会话 tight 容量上限（max_pending_batches=2），突发 15 条必触发容量拒绝，且被拒消息绝不执行
          cfg = BurstConfig.new(
            run_id: "burst-cap-reject",
            scenario_id: "admission-burst-capacity",
            seed: 7_i64,
            sessions: 1,
            active_sessions: 1,
            burst_size: 15,
            message_bytes: 64,
            max_pending_batches: 2_i64,
            max_pending_bytes: 100_000_i64,
            duplicate_probe_count: 3,
            expect_capacity_rejections: true
          )

          harness = AdmissionBurstHarness.new(monotonic_ms: deterministic_step_clock(1.0))
          res = harness.run(cfg, burst_spec_db("capacity-reject"))

          res.correctness_passed.should be_true
          res.rejected.should be > 0_i64
          (res.admitted + res.rejected).should eq(15_i64)
          res.completed.should eq(res.admitted)
          res.per_session_rejections["agent:bench:acc0:local:sess-0"].should eq(res.rejected)
          res.reconciliation.rejected_executed_count.should eq(0_i64)
          res.reconciliation.db_inputs_total.should eq(res.admitted)
          res.reconciliation.db_members_total.should eq(res.admitted)
          res.reconciliation.db_batches_running.should eq(0_i64)
          res.reconciliation.duplicate_probes_matched.should eq(res.reconciliation.duplicate_probes_sent)

          # 非预期拒绝场景（expect_capacity_rejections=false）触发容量拒绝必须判 correctness_passed=false
          strict_reject_cfg = BurstConfig.new(
            run_id: "burst-unexpected-reject-bytes",
            scenario_id: "admission-burst-strict",
            seed: 7_i64,
            sessions: 1,
            active_sessions: 1,
            burst_size: 4,
            message_bytes: 128,
            max_batch_bytes: 32_i64,
            expect_capacity_rejections: false
          )
          strict_res = harness.run(strict_reject_cfg, burst_spec_db("unexpected-reject"))
          strict_res.correctness_passed.should be_false
          strict_res.failures.any?(&.code.==("unexpected_rejection")).should be_true
          strict_res.reconciliation.rejected_executed_count.should eq(0_i64)
        end

        it "fails correctness on lingering running batches, missing members, or sampler clock faults (验收④)" do
          cfg = BurstConfig.new(
            run_id: "burst-fault-running",
            scenario_id: "admission-burst-fault",
            seed: 11_i64,
            sessions: 2,
            active_sessions: 2,
            burst_size: 6,
            message_bytes: 64
          )

          # 1) 故障注入：人为把 1 条已完成批次篡改为 running（模拟遗留未 settle 批次）→ 必须判失败
          harness = AdmissionBurstHarness.new(monotonic_ms: deterministic_step_clock(1.0))
          res_running = harness.run(cfg, burst_spec_db("fault-running"),
            ->(store : ::Sebas::Platform::Store::Store, _reg : Registry) do
              store.db.exec("UPDATE session_batches SET status = 'running' WHERE rowid = (SELECT MIN(rowid) FROM session_batches)")
              nil
            end
          )
          res_running.correctness_passed.should be_false
          res_running.reconciliation.db_batches_running.should eq(1_i64)
          res_running.failures.any?(&.code.==("lingering_running_batches")).should be_true

          # 2) 故障注入：删除 1 条成员关系（模拟孤儿空批/成员丢失）→ 必须判失败
          res_missing = harness.run(cfg, burst_spec_db("fault-member"),
            ->(store : ::Sebas::Platform::Store::Store, _reg : Registry) do
              store.db.exec("DELETE FROM session_batch_members WHERE rowid = (SELECT MIN(rowid) FROM session_batch_members)")
              nil
            end
          )
          res_missing.correctness_passed.should be_false
          res_missing.reconciliation.orphan_empty_batches.should eq(1_i64)
          res_missing.failures.any?(&.code.==("member_count_mismatch")).should be_true
          res_missing.failures.any?(&.code.==("orphan_empty_batches")).should be_true

          # 3) 热点分布 + open-loop 注入窗口（不实际 sleep，注入空 sleep_fn 保持单测快速确定性）
          sleep_calls = 0
          hot_harness = AdmissionBurstHarness.new(
            monotonic_ms: deterministic_step_clock(0.1),
            sleep_fn: ->(_span : Time::Span) { sleep_calls += 1; nil }
          )
          hot_cfg = BurstConfig.new(
            run_id: "burst-hot",
            scenario_id: "admission-burst-hot",
            seed: 99_i64,
            sessions: 5,
            active_sessions: 5,
            burst_size: 25,
            message_bytes: 128,
            injection_window_ms: 50_i64,
            distribution: "hot_session"
          )
          hot_res = hot_harness.run(hot_cfg, burst_spec_db("hot-session"))
          hot_res.correctness_passed.should be_true
          hot_res.measured.should be_true
          sleep_calls.should be > 0
          hot_count = hot_res.event_samples.count { |sample| sample.session_key == "agent:bench:acc0:local:sess-0" }
          hot_count.should be > 10
        end
      end
    end
  end
end
