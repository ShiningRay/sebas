require "spec"
require "file_utils"
require "json"
require "../../../src/platform/store/store"
require "../../../src/sessions/scheduling/registry"

# spec 助手（Crystal 1.22 不允许 def 直接出现在 describe 块内，置于顶层）
def stage_clock_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-stage-clock-spec", name]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def fetch_stage_batch(store : ::Sebas::Platform::Store::Store, batch_id : String) : ::Sebas::Platform::Store::Store::SessionBatchRow
  store.session_batch(batch_id) || raise "expected session_batch #{batch_id} to exist"
end

def stage_test_policy(mode : String = "queue", max_messages : Int64 = 20_i64) : ::Sebas::Sessions::Scheduling::PolicySnapshot
  ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
    mode, 100_000_i64, 500_000_i64, max_messages,
    10_000_i64, false, "session", 1_i64, 10_i64, 100_000_i64, false, 300_i64, 16_i64, 30_000_i64
  )
end

def admit_batch_at(store : ::Sebas::Platform::Store::Store, batch_id : String,
                   session_key : String = "sess-1", seq : Int64 = 1) : Nil
  policy = stage_test_policy("debounce")
  store.admit_new_batch(
    ::Sebas::Sessions::Scheduling::Batch.new(
      batch_id: batch_id, session_key: session_key,
      status: ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
      policy_snapshot: policy,
      first_seq: seq, last_seq: seq, created_at: "2026-12-02T00:00:00Z",
      sealed_at: nil, seal_reason: nil
    ),
    ::Sebas::Sessions::Scheduling::InputEnvelope.new(
      "evt-#{batch_id}", session_key, "email", "peer", seq,
      "2026-12-02T00:00:00Z", nil, "hello", policy
    ),
    0
  )
end

def full_dispatch(store : ::Sebas::Platform::Store::Store, batch_id : String) : Nil
  store.transition_session_batch(batch_id,
    ::Sebas::Sessions::Scheduling::BatchStatus::Collecting,
    ::Sebas::Sessions::Scheduling::BatchStatus::Sealed, "flush")
  store.transition_session_batch(batch_id,
    ::Sebas::Sessions::Scheduling::BatchStatus::Sealed,
    ::Sebas::Sessions::Scheduling::BatchStatus::Queued)
  store.transition_session_batch(batch_id,
    ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
    ::Sebas::Sessions::Scheduling::BatchStatus::Running)
end

def settle_done(store : ::Sebas::Platform::Store::Store, batch_id : String) : Nil
  moves = [::Sebas::Platform::Store::Store::MemberMove.new(
    ::Sebas::Sessions::Scheduling::InputStatus::Dispatched,
    ::Sebas::Sessions::Scheduling::InputStatus::Done, nil
  )]
  store.settle_batch(batch_id,
    ::Sebas::Sessions::Scheduling::BatchStatus::Running,
    ::Sebas::Sessions::Scheduling::BatchStatus::Done, moves)
end

# 单调步进钟：每次读取先步进再返回（首读 = start + step），模拟真实单调时钟
def stepped_clock(start_ms : Float64, step_ms : Float64)
  current = start_ms
  -> { current += step_ms; current }
end

# 模拟 StageClock 内部非读钟路径异常（验证 SessionScheduler#sample_stage 外层防御不静默吞错）
class FaultyDispatchStageClock < ::Sebas::Sessions::Scheduling::StageClock
  def record_dispatch(batch_id : String, cross_process : Bool = false) : Int32
    raise "unexpected sampler bug on #{batch_id}"
  end
end

module Sebas
  module Sessions
    module Scheduling
      describe "Sebas::Sessions::Scheduling::StageClock (M6.6-WP2 单调时钟采样)" do
        it "correlates admission/dispatch/settle per attempt with one monotonic clock domain" do
          clock = StageClock.new("run-001", "admission-burst-10s",
            clock: stepped_clock(1000.0, 5.0))
          store = stage_clock_store("correlate")
          admit_batch_at(store, "b-a")
          full_dispatch(store, "b-a")
          settle_done(store, "b-a")

          clock.record_admission("b-a", "evt-b-a")
          clock.record_dispatch("b-a")
          clock.record_settle("b-a")

          samples = clock.stage_samples
          samples.size.should eq(1)
          s = samples[0]
          s.batch_id.should eq("b-a")
          s.attempt.should eq(1)
          s.event_ids.should eq(["evt-b-a"])
          s.clock_domain.should eq(CLOCK_DOMAIN_MONOTONIC)
          s.cross_process.should be_false
          s.admitted_monotonic_ms.should eq(1005.0)
          s.dispatched_monotonic_ms.should eq(1010.0)
          s.settled_monotonic_ms.should eq(1015.0)
          s.queue_wait_ms.should eq(5.0)
          s.exec_duration_ms.should eq(5.0)
          s.end_to_end_ms.should eq(10.0)
          s.missing_reason.should be_nil
          s.to_json.to_s.should contain("run-001")
          s.to_json.to_s.should_not contain("dispatched_at")
          s.to_json.to_s.should_not contain("settled_at")

          # 同一时钟域：admitted < dispatched < settled
          admitted = s.admitted_monotonic_ms || raise "expected admitted"
          dispatched = s.dispatched_monotonic_ms || raise "expected dispatched"
          settled = s.settled_monotonic_ms || raise "expected settled"
          (admitted < dispatched).should be_true
          (dispatched < settled).should be_true

          proj = clock.summary_projection
          proj["measured"].as_bool.should be_true
          proj["attempt_count"].as_i64.should eq(1)
          proj["clock_domain"].as_s.should eq("monotonic_single_process")
          proj["cross_process_merged"].as_bool.should be_false
          proj["failures"].as_a.should be_empty
          meas = clock.measurement_projection
          meas["clock_domain"].as_s.should eq("monotonic_single_process")
          meas["event_sample_count"].as_i64.should eq(1)
          meas["sampler_failures"].as_a.should be_empty
          store.close
        end

        it "keeps multiple attempts as separate samples without overwriting (attempt 语义)" do
          clock = StageClock.new("run-002", "admission-burst-10s",
            clock: stepped_clock(2000.0, 10.0))
          store = stage_clock_store("attempts")
          admit_batch_at(store, "b-r")
          full_dispatch(store, "b-r")

          # 第一次 attempt
          clock.record_admission("b-r", "evt-b-r")
          clock.record_dispatch("b-r")

          # 强杀重启语义：running → queued 回退（重派）
          moves = [::Sebas::Platform::Store::Store::MemberMove.new(
            ::Sebas::Sessions::Scheduling::InputStatus::Dispatched,
            ::Sebas::Sessions::Scheduling::InputStatus::Batched, nil
          )]
          store.settle_batch("b-r",
            ::Sebas::Sessions::Scheduling::BatchStatus::Running,
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued, moves)
          clock.record_requeue("b-r")

          # 第二次 attempt：重派 + 完成
          store.transition_session_batch("b-r",
            ::Sebas::Sessions::Scheduling::BatchStatus::Queued,
            ::Sebas::Sessions::Scheduling::BatchStatus::Running)
          clock.record_dispatch("b-r")
          clock.record_settle("b-r")

          samples = clock.stage_samples
          samples.size.should eq(2)

          first, second = samples[0], samples[1]
          first.batch_id.should eq("b-r")
          first.attempt.should eq(1)
          first.admitted_monotonic_ms.should eq(2010.0)
          first.dispatched_monotonic_ms.should eq(2020.0)
          first.settled_monotonic_ms.should be_nil
          first.outcome.should eq("requeued")
          first.missing_reason.should eq("requeue_recovery: requeued before settle")

          second.attempt.should eq(2)
          second.admitted_monotonic_ms.should eq(2010.0)
          second.dispatched_monotonic_ms.should eq(2030.0)
          second.settled_monotonic_ms.should eq(2040.0)
          second.missing_reason.should be_nil

          # 两次 attempt 的 dispatch 时刻不覆盖合并
          first.dispatched_monotonic_ms.should_not eq(second.dispatched_monotonic_ms)

          proj = clock.summary_projection
          proj["attempt_count"].as_i64.should eq(2)
          proj["failures"].as_a.size.should eq(0)
          store.close
        end

        it "records sampler failures explicitly and never fabricates zero-delay samples" do
          boom = true
          clock = StageClock.new("run-003", "admission-burst-10s",
            clock: -> {
              if boom
                raise IO::Error.new("monotonic clock unavailable")
              else
                3000.0
              end
            })

          clock.record_admission("b-x", "evt-b-x")
          clock.record_dispatch("b-x")
          boom = false
          clock.record_settle("b-x")

          clock.failures.size.should eq(2)
          clock.failures[0].code.should eq("admission_clock_failed")
          clock.failures[0].stage.should eq("admission")
          clock.failures[1].code.should eq("dispatch_clock_failed")
          clock.failures[1].stage.should eq("dispatch")

          samples = clock.stage_samples
          samples.size.should eq(1)
          s = samples[0]
          s.admitted_monotonic_ms.should be_nil
          s.dispatched_monotonic_ms.should be_nil
          s.settled_monotonic_ms.should eq(3000.0)
          s.exec_duration_ms.should be_nil
          s.end_to_end_ms.should be_nil
          s.missing_reason.should_not be_nil

          proj = clock.summary_projection
          proj["measured"].as_bool.should be_false
          proj["clock_domain"].as_s.should eq("unmeasured")
          proj["failures"].as_a.size.should eq(2)
        end

        it "disables precise duration diffs on cross-process samples and marks the clock domain" do
          clock = StageClock.new("run-004", "recovery", clock_domain: CLOCK_DOMAIN_CROSS_PROCESS)

          clock.record_admission("b-c", "evt-b-c")
          clock.record_dispatch("b-c", cross_process: true)
          clock.record_settle("b-c")

          samples = clock.stage_samples
          s = samples[0]
          s.cross_process.should be_true
          s.clock_domain.should eq(CLOCK_DOMAIN_CROSS_PROCESS)
          s.exec_duration_ms.should be_nil
          s.queue_wait_ms.should be_nil
          s.end_to_end_ms.should be_nil

          proj = clock.summary_projection
          proj["clock_domain"].as_s.should eq("cross_process_marked")
          proj["cross_process_merged"].as_bool.should be_false
        end

        it "reports settle timestamps preceding dispatch as clock_regression failures" do
          fixed = 5000.0
          clock = StageClock.new("run-005", "admission-burst-10s", clock: -> { fixed })
          clock.record_dispatch("b-e")
          fixed = 4000.0
          clock.record_settle("b-e")

          clock.failures.any? { |failure| failure.code == "clock_regression" && failure.stage == "settle" }.should be_true
          s = clock.stage_samples[0]
          s.settled_monotonic_ms.should be_nil
          s.missing_reason.should eq("clock_regression: settle timestamp 4000.0 preceded dispatch timestamp 5000.0 for b-e")
        end

        it "reports dispatch timestamps preceding admission as clock_regression and avoids backfilling after admission failure" do
          # 1) dispatch 早于 admission：对称记录 clock_regression
          fixed = 5000.0
          clock = StageClock.new("run-005b", "admission-burst-10s", clock: -> { fixed })
          clock.record_admission("b-reg", "evt-reg")
          fixed = 4500.0
          clock.record_dispatch("b-reg")

          clock.failures.any? { |failure| failure.code == "clock_regression" && failure.stage == "dispatch" }.should be_true
          reg_sample = clock.stage_samples[0]
          reg_sample.dispatched_monotonic_ms.should be_nil
          reg_sample.queue_wait_ms.should be_nil
          reg_sample.missing_reason.should eq("clock_regression: dispatch timestamp 4500.0 preceded admission timestamp 5000.0 for b-reg")

          # 2) 首事件 admission 读钟失败后，第二条事件成功不再回填批次级 admitted_monotonic_ms
          fail_first = true
          clock2 = StageClock.new("run-005c", "debounce-missing", clock: -> {
            if fail_first
              fail_first = false
              raise IO::Error.new("transient clock fault")
            end
            6000.0
          })
          clock2.record_admission("b-miss", "evt-m1")
          clock2.record_admission("b-miss", "evt-m2")
          clock2.record_dispatch("b-miss")
          clock2.record_settle("b-miss")

          clock2.event_admissions.size.should eq(2)
          clock2.event_admissions[0].admitted_monotonic_ms.should be_nil
          clock2.event_admissions[1].admitted_monotonic_ms.should eq(6000.0)
          miss_sample = clock2.stage_samples[0]
          miss_sample.admitted_monotonic_ms.should be_nil
          miss_sample.queue_wait_ms.should be_nil
          miss_sample.end_to_end_ms.should be_nil
          miss_sample.missing_reason.should_not be_nil
        end

        it "keeps persisted wall clocks out of precise duration calculation and exposes reconciliation keys only" do
          store = stage_clock_store("wall-clock-keys")
          admit_batch_at(store, "b-w")
          full_dispatch(store, "b-w")
          settle_done(store, "b-w")

          row = fetch_stage_batch(store, "b-w")
          dispatched = row.dispatched_at || raise "expected dispatched_at"
          settled = row.settled_at || raise "expected settled_at"
          # 持久墙钟仅作对账关联键：StageSample 不携带墙钟字段，两域不混算
          sample = StageClock.new("run-006", "x").tap do |stage_clock|
            stage_clock.record_dispatch("b-w")
            stage_clock.record_settle("b-w")
          end.stage_samples[0]
          sample.to_json.to_s.should_not contain("dispatched_at")
          sample.to_json.to_s.should_not contain(dispatched)
          sample.to_json.to_s.should_not contain(settled)
          store.close
        end

        it "integrates with Registry and SessionScheduler across dispatch handoff retry without overwriting attempts" do
          store = stage_clock_store("registry-retry")
          clock = StageClock.new("run-007", "retry-handoff", clock: stepped_clock(100.0, 10.0))
          registry = Registry.new(store)
          registry.stage_clock = clock

          dispatched_batches = Array(String).new
          fail_first = true
          registry.dispatch_handler = ->(_session : String, payload : String) do
            batch_id = JSON.parse(payload)["batch_id"].as_s
            if fail_first
              fail_first = false
              raise "pool busy"
            end
            dispatched_batches << batch_id
          end

          env = InputEnvelope.new(
            "evt-retry-1", "sess-retry", "email", "alice", 0_i64,
            "2026-12-02T00:00:00Z", nil, "hello", stage_test_policy("queue")
          )
          receipt = registry.admit(env)
          receipt.status.should eq("accepted")
          batch_id = receipt.batch_id

          # 首次派发交接失败 → 回退 queued，阶段墙钟均被清空
          after_fail = fetch_stage_batch(store, batch_id)
          after_fail.status.should eq("queued")
          after_fail.dispatched_at.should be_nil
          after_fail.settled_at.should be_nil

          # 恢复重派 → 第二次 attempt 派发成功并写 dispatched_at，随后完成写 settled_at
          registry.recover_dispatch.should eq(1)
          dispatched_batches.should eq([batch_id])
          after_retry = fetch_stage_batch(store, batch_id)
          after_retry.status.should eq("running")
          after_retry.dispatched_at.should_not be_nil
          after_retry.settled_at.should be_nil

          registry.batch_done("sess-retry", batch_id)
          after_done = fetch_stage_batch(store, batch_id)
          after_done.status.should eq("done")
          after_done.dispatched_at.should eq(after_retry.dispatched_at)
          after_done.settled_at.should_not be_nil

          # 单调时钟采样：两次 attempt 独立保留，均关联同一 event_id 与 batch_id
          samples = clock.stage_samples
          samples.size.should eq(2)
          samples[0].attempt.should eq(1)
          samples[0].event_ids.should eq(["evt-retry-1"])
          samples[0].admitted_monotonic_ms.should eq(110.0)
          samples[0].dispatched_monotonic_ms.should eq(120.0)
          samples[0].settled_monotonic_ms.should be_nil
          samples[0].outcome.should eq("requeued")
          samples[0].missing_reason.should eq("dispatch_handoff_failed: pool busy")

          samples[1].attempt.should eq(2)
          samples[1].event_ids.should eq(["evt-retry-1"])
          samples[1].admitted_monotonic_ms.should eq(110.0)
          samples[1].dispatched_monotonic_ms.should eq(130.0)
          samples[1].settled_monotonic_ms.should eq(140.0)
          samples[1].outcome.should eq("done")
          samples[1].missing_reason.should be_nil
          samples[1].exec_duration_ms.should eq(10.0)
          store.close
        end

        it "samples multi-event debounce batches without per-event stage clock writes and isolates sampler failures" do
          store = stage_clock_store("debounce-and-fault")
          clock = StageClock.new("run-008", "debounce-2", clock: stepped_clock(500.0, 5.0))
          registry = Registry.new(store)
          registry.stage_clock = clock

          dispatched = Array(String).new
          registry.dispatch_handler = ->(_session : String, payload : String) do
            dispatched << JSON.parse(payload)["batch_id"].as_s
          end

          policy = stage_test_policy("debounce", max_messages: 2_i64)
          r1 = registry.admit(InputEnvelope.new("evt-d1", "sess-d", "email", "bob", 0_i64,
            "2026-12-02T00:00:00Z", nil, "m1", policy))
          # 第一条仍在 collecting：无 dispatched_at / settled_at
          mid = fetch_stage_batch(store, r1.batch_id)
          mid.status.should eq("collecting")
          mid.dispatched_at.should be_nil
          mid.settled_at.should be_nil

          r2 = registry.admit(InputEnvelope.new("evt-d2", "sess-d", "email", "bob", 0_i64,
            "2026-12-02T00:00:00Z", nil, "m2", policy))
          r2.batch_id.should eq(r1.batch_id)
          dispatched.should eq([r1.batch_id])

          registry.batch_done("sess-d", r1.batch_id)

          clock.event_admissions.map(&.event_id).should eq(["evt-d1", "evt-d2"])
          samples = clock.stage_samples
          samples.size.should eq(1)
          samples[0].event_ids.should eq(["evt-d1", "evt-d2"])
          samples[0].admitted_monotonic_ms.should eq(505.0)
          samples[0].dispatched_monotonic_ms.should eq(515.0)
          samples[0].settled_monotonic_ms.should eq(520.0)

          # 采样器时钟异常不得中断调度主链
          broken_clock = StageClock.new("run-009", "broken-clock",
            clock: -> : Float64 { raise IO::Error.new("clock broken") })
          registry.stage_clock = broken_clock
          r3 = registry.admit(InputEnvelope.new("evt-d3", "sess-d", "email", "bob", 0_i64,
            "2026-12-02T00:00:00Z", nil, "m3", stage_test_policy("queue")))
          r3.status.should eq("accepted")
          registry.batch_done("sess-d", r3.batch_id)
          fetch_stage_batch(store, r3.batch_id).status.should eq("done")
          broken_clock.failures.size.should eq(3)
          broken_clock.summary_projection["measured"].as_bool.should be_false

          # StageClock 非读钟路径抛异常：外层 sample_stage 隔离主链且显式登记 failures（绝不静默吞错）
          faulty_clock = FaultyDispatchStageClock.new("run-010", "faulty-sampler",
            clock: stepped_clock(700.0, 5.0))
          registry.stage_clock = faulty_clock
          r4 = registry.admit(InputEnvelope.new("evt-d4", "sess-d", "email", "bob", 0_i64,
            "2026-12-02T00:00:00Z", nil, "m4", stage_test_policy("queue")))
          r4.status.should eq("accepted")
          registry.batch_done("sess-d", r4.batch_id)
          fetch_stage_batch(store, r4.batch_id).status.should eq("done")
          faulty_clock.failures.any? do |failure|
            failure.code == "dispatch_sampler_error" && failure.stage == "dispatch" &&
              failure.message.includes?("unexpected sampler bug")
          end.should be_true
          store.close
        end
      end
    end
  end
end
