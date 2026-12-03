require "json"
require "../../src/platform/store/store"
require "../../src/providers/fake_provider"
require "../../src/agents/pool"
require "../../src/agents/runtime"
require "../../src/sessions/scheduling/registry"
require "../../src/sessions/scheduling/recovery"
require "../../src/sessions/scheduling/stage_clock"
require "./recovery_types"
require "./recovery_reconciler"
require "./recovery_seeder"

# 崩溃恢复成本与正确性基线执行器（M6.6-WP5，#355；契约 runtime-benchmark.md §2、§3.1、§6）。
#
# 支持两种模式：
# 1. 真实强杀重启（real_process_kill）：子进程 A 构造崩溃点并保持活跃 SQLite WAL 连接，
#    由编排器施加不可拦截 OS 强杀（KILL/TerminateProcess），再起全新进程 B 重开同库恢复与对账；
# 2. 进程内模拟重启（simulated_reopen）：用于快速确定性单测与负向篡改门槛验证。
module Sebas
  module Bench
    module Recovery
      # 恢复期在途观测器（所有 Atomic(T) 均直接作用于 @ivar）
      private class RecoveryTracker
        @concurrent = Atomic(Int32).new(0)
        @redispatched_settled = Atomic(Int64).new(0_i64)
        getter drain_channel = Channel(Nil).new(1)

        def enter : Nil
          @concurrent.add(1)
        end

        def mark_settled : Nil
          @redispatched_settled.add(1_i64)
        end

        def leave_and_signal : Nil
          @concurrent.add(-1)
          select
          when @drain_channel.send(nil)
          else
          end
        end

        def settled_count : Int64
          @redispatched_settled.get
        end

        def current_concurrent : Int32
          @concurrent.get
        end
      end

      class Harness
        @monotonic_ms : (-> Float64)

        def initialize(monotonic_ms : (-> Float64)? = nil)
          @monotonic_ms = monotonic_ms || ::Sebas::Sessions::Scheduling::StageClock.default_clock
        end

        # 阶段 A（构造可复现崩溃点）：写入历史已完成与 5 类未完成批次 + 中断任务，原子落盘 manifest.json。
        def seed_crash_state(config : RecoveryConfig, work_dir : Path,
                             hold_open : Bool = false) : Tuple(CrashManifest, ::Sebas::Platform::Store::Store?)
          config.validate!
          Dir.mkdir_p(work_dir)
          clean_workspace_files(work_dir)

          db_path = work_dir / "bench.db"
          deliveries_path = work_dir / "deliveries.jsonl"
          store = ::Sebas::Platform::Store::Store.new(db_path)
          manifest = Seeder.seed_all(config, store, deliveries_path, @monotonic_ms)
          atomic_write(work_dir / "manifest.json", "#{manifest.to_json}\n")

          if hold_open
            {manifest, store}
          else
            store.close
            {manifest, nil}
          end
        end

        # 阶段 B（重启恢复与全量对账）：在重启后的独立单进程单调时钟域内测量恢复全链路
        def run_recovery_phase(config : RecoveryConfig, work_dir : Path,
                               crash_kill_duration_ms : Float64? = nil,
                               extra_post_recover_hook : (::Sebas::Platform::Store::Store, CrashManifest -> Nil)? = nil) : RecoveryResult
          config.validate!
          manifest = CrashManifest.from_json(File.read(work_dir / "manifest.json"))
          db_path = work_dir / "bench.db"
          deliveries_path = work_dir / "deliveries.jsonl"

          rss_start, rss_reason = Reconciler.sample_rss(config.rss_sampling)
          sqlite_db_start, sqlite_wal_start = Reconciler.sample_sqlite_sizes(db_path)

          # 1. 重启开库（SQLite WAL 自动前滚恢复）
          t0 = @monotonic_ms.call
          store = ::Sebas::Platform::Store::Store.new(db_path)
          t1 = @monotonic_ms.call
          store_reopen_ms = Reconciler.pos_diff(t0, t1)

          begin
            execute_recovery_pipeline(
              config, store, db_path, deliveries_path, manifest,
              crash_kill_duration_ms, store_reopen_ms,
              rss_start, rss_reason, sqlite_db_start, sqlite_wal_start,
              extra_post_recover_hook
            )
          ensure
            store.close
          end
        end

        # 进程内模拟重启（单测与负向篡改验证用）
        def run_simulated_reopen(config : RecoveryConfig, work_dir : Path,
                                 extra_post_recover_hook : (::Sebas::Platform::Store::Store, CrashManifest -> Nil)? = nil) : RecoveryResult
          seed_crash_state(config, work_dir, hold_open: false)
          run_recovery_phase(config, work_dir, nil, extra_post_recover_hook)
        end

        private def execute_recovery_pipeline(config : RecoveryConfig,
                                              store : ::Sebas::Platform::Store::Store,
                                              db_path : Path,
                                              deliveries_path : Path,
                                              manifest : CrashManifest,
                                              crash_kill_duration_ms : Float64?,
                                              store_reopen_ms : Float64,
                                              rss_start : Float64?,
                                              rss_reason : String?,
                                              sqlite_db_start : Int64,
                                              sqlite_wal_start : Int64,
                                              extra_post_recover_hook : (::Sebas::Platform::Store::Store, CrashManifest -> Nil)?) : RecoveryResult
          failures = [] of RecoveryFailure

          # 2. 任务表崩溃恢复（store.recover!）
          t_task_s = @monotonic_ms.call
          interrupted_tasks = store.recover!
          t_task_e = @monotonic_ms.call
          task_recover_ms = Reconciler.pos_diff(t_task_s, t_task_e)

          # 3. 调度批次恢复扫描（Recovery.recover_stale）+ 立即断言阶段墙钟契约
          t_stale_s = @monotonic_ms.call
          stale_summary = ::Sebas::Sessions::Scheduling::Recovery.recover_stale(store)
          t_stale_e = @monotonic_ms.call
          stale_scan_ms = Reconciler.pos_diff(t_stale_s, t_stale_e)
          post_scan = Reconciler.verify_post_stale_scan(store, manifest, failures)

          # 4. 未完成 intents 幂等重放 + 中断任务续跑收敛
          executor = Seeder.build_executor(deliveries_path, "post_recovery")
          t_rep_s = @monotonic_ms.call
          memo_short, fail_closed_unk = replay_unfinished_intents(store, executor)
          resumed_tasks = resume_interrupted_tasks(store, interrupted_tasks)
          t_rep_e = @monotonic_ms.call
          intent_replay_ms = Reconciler.pos_diff(t_rep_s, t_rep_e)

          # 5. 装配真实 Registry + StageClock + Pool + AgentRuntime + FakeProvider 重派并排空
          stage_clock = ::Sebas::Sessions::Scheduling::StageClock.new(
            config.run_id, config.scenario_id, clock: @monotonic_ms
          )
          registry = ::Sebas::Sessions::Scheduling::Registry.new(store)
          registry.stage_clock = stage_clock

          provider = ::Sebas::Providers::FakeProvider.new("fake/recovery", [] of String)
          provider.delay = config.provider_delay_ms.milliseconds
          runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
          tracker = RecoveryTracker.new

          pool = ::Sebas::Agents::Pool.new(config.pool_max_concurrency, config.pool_session_queue_capacity) do |job|
            handle_recovered_batch(store, registry, runtime, provider, executor, tracker, job)
          end
          registry.dispatch_handler = ->(session_key : String, payload : String) do
            pool.enqueue(session_key, payload)
          end

          t_kick_s = @monotonic_ms.call
          registry.recover_dispatch
          t_kick_e = @monotonic_ms.call
          dispatch_kick_ms = Reconciler.pos_diff(t_kick_s, t_kick_e)

          expected_redispatch = config.expected_redispatch_batches.to_i64
          drained = wait_recovery_drain(store, tracker, expected_redispatch, config.drain_timeout_ms)
          t_drain_e = @monotonic_ms.call
          drain_time_ms = Reconciler.pos_diff(t_kick_e, t_drain_e)

          unless drained
            failures << RecoveryFailure.new("recovery_drain_timeout", "drain",
              "恢复排空超时（超过 #{config.drain_timeout_ms}ms 仍有未收敛批次）")
          end

          extra_post_recover_hook.try(&.call(store, manifest))
          pool.shutdown

          rss_end, _ = Reconciler.sample_rss(config.rss_sampling)
          sqlite_db_end, sqlite_wal_end = Reconciler.sample_sqlite_sizes(db_path)

          stage_clock.failures.each do |failure|
            failures << RecoveryFailure.new(failure.code, failure.stage, failure.message)
          end

          deliveries = load_deliveries(deliveries_path)
          failures_before_reconcile = failures.size
          recon = Reconciler.reconcile_final(
            store: store, manifest: manifest, stale_summary: stale_summary,
            post_scan: post_scan, deliveries: deliveries,
            redispatched_executed: tracker.settled_count,
            interrupted_tasks_resumed: resumed_tasks,
            memo_short_circuited: memo_short,
            fail_closed_unknown: fail_closed_unk,
            failures: failures, failures_before: failures_before_reconcile
          )

          event_samples = build_event_samples(config, store, manifest, stage_clock.stage_samples)
          exec_lats = event_samples.compact_map(&.recovery_exec_ms)
          lat_pct = Reconciler.percentiles(exec_lats)
          total_recovery_ms = store_reopen_ms + task_recover_ms + stale_scan_ms +
                              intent_replay_ms + dispatch_kick_ms + drain_time_ms
          tp = total_recovery_ms > 0.0 ? (config.total_unfinished_batches.to_f64 / (total_recovery_ms / 1000.0)) : nil

          measurement = stage_clock.measurement_projection
          measurement["event_sample_count"] = ::JSON::Any.new(event_samples.size.to_i64)
          if measurement["clock_domain"].as_s == "unmeasured" && stage_clock.failures.empty? && total_recovery_ms >= 0.0
            measurement["clock_domain"] = ::JSON::Any.new(::Sebas::Sessions::Scheduling::CLOCK_DOMAIN_MONOTONIC)
          end

          sqlite_total_start = sqlite_db_start + sqlite_wal_start
          sqlite_total_end = sqlite_db_end + sqlite_wal_end
          rss_delta = (rss_start && rss_end) ? Reconciler.round3(rss_end - rss_start) : nil

          RecoveryResult.new(
            run_id: config.run_id,
            scenario_id: config.scenario_id,
            tier: config.tier,
            crash_mode: config.crash_mode,
            measured: stage_clock.failures.empty? && total_recovery_ms >= 0.0,
            correctness_passed: recon.passed && failures.empty?,
            unfinished_batches_input: config.total_unfinished_batches.to_i64,
            completed_history_input: config.completed_history_batches.to_i64,
            unfinished_tasks_input: config.unfinished_tasks.to_i64,
            redispatched_completed: tracker.settled_count,
            fail_closed_batches: (manifest.running_dispatched_done_batches.size + manifest.running_dispatched_unknown_batches.size).to_i64,
            throughput_msg_per_sec: tp.try { |val| Reconciler.round3(val) },
            latency_ms: lat_pct,
            phases: RecoveryPhases.new(
              seed_duration_ms: manifest.seed_duration_ms,
              crash_kill_duration_ms: crash_kill_duration_ms.try { |val| Reconciler.round3(val) },
              store_reopen_ms: Reconciler.round3(store_reopen_ms),
              task_recover_ms: Reconciler.round3(task_recover_ms),
              stale_scan_ms: Reconciler.round3(stale_scan_ms),
              intent_replay_ms: Reconciler.round3(intent_replay_ms),
              dispatch_kick_ms: Reconciler.round3(dispatch_kick_ms),
              drain_time_ms: Reconciler.round3(drain_time_ms),
              total_recovery_ms: Reconciler.round3(total_recovery_ms)
            ),
            resources: RecoveryResources.new(
              rss_start_mb: rss_start.try { |val| Reconciler.round3(val) },
              rss_end_mb: rss_end.try { |val| Reconciler.round3(val) },
              rss_delta_mb: rss_delta,
              rss_missing_reason: rss_reason,
              sqlite_db_start_bytes: sqlite_db_start,
              sqlite_db_end_bytes: sqlite_db_end,
              sqlite_wal_start_bytes: sqlite_wal_start,
              sqlite_wal_end_bytes: sqlite_wal_end,
              sqlite_total_start_bytes: sqlite_total_start,
              sqlite_total_end_bytes: sqlite_total_end,
              sqlite_delta_bytes: sqlite_total_end - sqlite_total_start
            ),
            reconciliation: recon,
            measurement: measurement,
            failures: failures,
            event_samples: event_samples
          )
        end

        private def handle_recovered_batch(store : ::Sebas::Platform::Store::Store,
                                           registry : ::Sebas::Sessions::Scheduling::Registry,
                                           runtime : ::Sebas::Agents::AgentRuntime,
                                           provider : ::Sebas::Providers::FakeProvider,
                                           executor : ::Sebas::Tools::Executor,
                                           tracker : RecoveryTracker,
                                           job : ::Sebas::Agents::Job) : Nil
          tracker.enter
          begin
            batch_id = ::JSON.parse(job.payload)["batch_id"].as_s
            members = store.batch_inputs(batch_id)
            first_input = members.first?
            event_id = first_input ? first_input.event_id : ""
            content = first_input ? first_input.payload : ""

            store.record_intent(event_id, "message", %({"event_id":#{event_id.to_json}}))
            store.finish_intent(event_id, "dispatched")
            reply = runtime.run(
              job.session_key,
              ::Sebas::Agents::TurnContext.new(job.session_key, "rec:#{batch_id}", 1_i64),
              provider, executor,
              [::Sebas::Providers::Message.new("user", content)],
              nil, event_id
            )
            Seeder.send_via_tool(store, executor, job.session_key, event_id, "evt:#{event_id}|#{reply}")
            store.finish_intent(event_id, "done")
            registry.batch_done(job.session_key, batch_id)
            tracker.mark_settled
          ensure
            tracker.leave_and_signal
          end
        end

        private def replay_unfinished_intents(store : ::Sebas::Platform::Store::Store,
                                              executor : ::Sebas::Tools::Executor) : Tuple(Int64, Int64)
          memo_short = 0_i64
          fail_closed_unk = 0_i64
          store.unfinished_intents.each do |intent|
            next unless intent.kind == "message"
            session_key = store.session_input_session_key(intent.id) || Seeder.session_key_for(0)
            result = Seeder.send_via_tool(store, executor, session_key, intent.id, "evt:#{intent.id}|replay")
            if result.ok? && result.output.starts_with?("already delivered")
              memo_short += 1_i64
              store.finish_intent(intent.id, "done")
            elsif !result.ok? && (result.error || "").starts_with?("interrupted:")
              fail_closed_unk += 1_i64
              store.finish_intent(intent.id, "failed")
            end
          end
          {memo_short, fail_closed_unk}
        end

        private def resume_interrupted_tasks(store : ::Sebas::Platform::Store::Store,
                                             tasks : Array(::Sebas::Platform::Store::TaskRow)) : Int64
          resumed = 0_i64
          tasks.each do |task|
            store.resume_task(task.id)
            store.checkpoint(task.id, task.phase + 1)
            store.complete_task(task.id, "recovered")
            resumed += 1_i64
          end
          resumed
        end

        private def wait_recovery_drain(store : ::Sebas::Platform::Store::Store,
                                        tracker : RecoveryTracker,
                                        expected_redispatch : Int64, timeout_ms : Int64) : Bool
          deadline = @monotonic_ms.call + timeout_ms.to_f64
          Fiber.yield
          loop do
            if tracker.settled_count >= expected_redispatch && tracker.current_concurrent == 0
              rem = store.db.query_one(
                "SELECT COUNT(*) FROM session_batches WHERE status IN ('collecting', 'sealed', 'queued', 'running')",
                as: Int64
              )
              return true if rem == 0
            end
            return false if @monotonic_ms.call > deadline
            select
            when tracker.drain_channel.receive?
            when timeout(5.milliseconds)
            end
          end
        end

        private def clean_workspace_files(work_dir : Path) : Nil
          ["bench.db", "bench.db-wal", "bench.db-shm", "manifest.json", "deliveries.jsonl"].each do |name|
            target = work_dir / name
            File.delete(target) if File.file?(target)
          end
        end

        private def atomic_write(path : Path, content : String) : Nil
          tmp = Path["#{path}.tmp.#{Process.pid}"]
          File.write(tmp, content)
          File.rename(tmp, path)
        ensure
          File.delete(tmp) if tmp && File.file?(tmp)
        end

        private def load_deliveries(path : Path) : Array(DeliveryEntry)
          return [] of DeliveryEntry unless File.file?(path)
          entries = [] of DeliveryEntry
          File.each_line(path) do |line|
            stripped = line.strip
            next if stripped.empty?
            entries << DeliveryEntry.from_json(stripped)
          end
          entries
        end

        private def build_event_samples(config : RecoveryConfig,
                                        store : ::Sebas::Platform::Store::Store,
                                        manifest : CrashManifest,
                                        stage_samples : Array(::Sebas::Sessions::Scheduling::StageSample)) : Array(RecoveryEventSample)
          by_batch = stage_samples.each_with_object({} of String => ::Sebas::Sessions::Scheduling::StageSample) do |sample, map|
            map[sample.batch_id] = sample
          end
          categories = Hash(String, Tuple(String, String)).new
          manifest.queued_batches.each_with_index { |bid, idx| categories[bid] = {"queued", manifest.queued_events[idx]} }
          manifest.collecting_batches.each_with_index { |bid, idx| categories[bid] = {"collecting", manifest.collecting_events[idx]} }
          manifest.running_not_started_batches.each_with_index { |bid, idx| categories[bid] = {"running_not_started", manifest.running_not_started_events[idx]} }

          categories.map do |batch_id, info|
            cat, eid = info
            stage = by_batch[batch_id]?
            row = store.session_batch(batch_id)
            RecoveryEventSample.new(
              run_id: config.run_id,
              scenario_id: config.scenario_id,
              event_id: eid,
              session_key: row.try(&.session_key) || "",
              batch_id: batch_id,
              category: cat,
              outcome: stage.try(&.outcome) || "unknown",
              dispatched_monotonic_ms: stage.try(&.dispatched_monotonic_ms).try { |val| Reconciler.round3(val) },
              settled_monotonic_ms: stage.try(&.settled_monotonic_ms).try { |val| Reconciler.round3(val) },
              recovery_exec_ms: stage.try(&.exec_duration_ms).try { |val| Reconciler.round3(val) }
            )
          end
        end
      end
    end
  end
end
