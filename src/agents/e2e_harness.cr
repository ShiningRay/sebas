require "file_utils"
require "json"
require "../platform/store/store"
require "../log"
require "./pool"
require "./runtime"
require "./e2e_types"
require "./e2e_tracker"
require "./e2e_reconciler"
require "../sessions/scheduling/registry"
require "../sessions/scheduling/stage_clock"
require "../providers/providers"
require "../providers/fake_provider"
require "../tools/registry"
require "../tools/executor"
require "../channels/registry"

# 端到端突发与持续低频基线 harness（M6.6-WP4，#354；契约 runtime-benchmark.md §4、§6）。
#
# 真实装配链路：Registry/SessionScheduler（持久 admission + queue 模式逐消息一批）→
# dispatch → Pool（max_concurrency 信号量 + per-session 串行 worker）→ 真实
# AgentRuntime 执行体 + FakeProvider（零/固定延迟、可选受控失败）→ batch_done
# 合法 settle（成员 done/failed + 批次终态同一事务）。
#
# 核心不变量：
# - open-loop 注入按独立日程进行，绝不随完成速度降载（§4.4；burst 零延迟连续注入不逐条让出）；
# - drain_time_ms 严格自最后一条注入完毕起算至全部批次合法 settle（排空后再做重投探测与钩子）；
# - 同会话保序、跨会话零串扰（SQLite 成员核对 + 全表 transcript 标记扫描）；
# - Pool max_concurrency 上限可证、副作用与受控失败终态全对账；
# - 零延迟对照与固定延迟显式区隔，不把固定 provider 延迟称为平台性能。
module Sebas
  module Agents
    # 端到端基线执行器（真实 Scheduler + Pool + AgentRuntime + FakeProvider + Store）
    class E2EHarness
      @monotonic_ms : (-> Float64)
      @sleep_fn : (Time::Span -> Nil)

      def initialize(monotonic_ms : (-> Float64)? = nil, sleep_fn : (Time::Span -> Nil)? = nil)
        @monotonic_ms = monotonic_ms || ::Sebas::Sessions::Scheduling::StageClock.default_clock
        @sleep_fn = sleep_fn || ->(span : Time::Span) { ::sleep(span) }
      end

      # 仅清理目标 SQLite 文件（主库 + WAL/SHM），绝不递归删除调用方传入的父目录
      def run(config : E2EConfig, db_path : Path,
              extra_post_drain_hook : (::Sebas::Platform::Store::Store, ::Sebas::Sessions::Scheduling::Registry -> Nil)? = nil) : E2EResult
        config.validate!
        Dir.mkdir_p(db_path.dirname)
        clean_sqlite_files(db_path)
        store = ::Sebas::Platform::Store::Store.new(db_path)
        begin
          run_with_store(config, store, db_path, extra_post_drain_hook)
        ensure
          store.close
        end
      end

      def run_with_store(config : E2EConfig, store : ::Sebas::Platform::Store::Store,
                         db_path : Path? = nil,
                         extra_post_drain_hook : (::Sebas::Platform::Store::Store, ::Sebas::Sessions::Scheduling::Registry -> Nil)? = nil) : E2EResult
        config.validate!

        # 阶段 1：负载生成（与预热、admission、排空严格分开计时）
        gen_start = @monotonic_ms.call
        warmup_plan = generate_warmup_workload(config)
        planned = generate_measured_workload(config)
        gen_end = @monotonic_ms.call
        generation_duration_ms = E2EReconciler.pos_diff(gen_start, gen_end)

        # 装配真实 Scheduler + Pool + AgentRuntime + FakeProvider + Store
        provider = Providers::FakeProvider.new("fake/e2e", [] of String)
        provider.delay = config.provider_delay_ms.milliseconds
        provider.failure_every = config.failure_every

        registry = ::Sebas::Sessions::Scheduling::Registry.new(store)
        tools_registry = Tools::Registry.new
        channels_registry = Channels::Registry.new
        executor = Tools::Executor.new(tools_registry, channels_registry)
        runtime = AgentRuntime.new(store, nil)
        tracker = E2ERunTracker.new

        pool = Pool.new(config.pool_max_concurrency, config.pool_session_queue_capacity) do |job|
          handle_turn(store, registry, runtime, provider, executor, tracker, job)
        end
        registry.dispatch_handler = ->(session_key : String, payload : String) do
          batch_id = ::JSON.parse(payload)["batch_id"].as_s
          tracker.record_dispatch(batch_id)
          pool.enqueue(session_key, payload)
        end

        rss_start, rss_reason = E2EReconciler.sample_rss(config.rss_sampling)
        sqlite_db_start, sqlite_wal_start = E2EReconciler.sample_sqlite_sizes(db_path)

        # 预热阶段（仅 sustained 且配置预热时执行；测量窗外完全排空，不计入测量吞吐与分位）
        warmup_start = @monotonic_ms.call
        warmup_admitted, warmup_drained = run_warmup(config, registry, tracker, warmup_plan)
        warmup_end = @monotonic_ms.call
        warmup_duration_ms = E2EReconciler.pos_diff(warmup_start, warmup_end)
        warmup_done_db = store.db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'done'", as: Int64)
        warmup_failed_db = store.db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'failed'", as: Int64)

        # 预热排空后挂载 StageClock 并开启测量态：保证 measurement 仅统计测量窗事件
        stage_clock = ::Sebas::Sessions::Scheduling::StageClock.new(
          config.run_id, config.scenario_id, clock: @monotonic_ms
        )
        registry.stage_clock = stage_clock
        tracker.measuring = true

        # 阶段 2：open-loop 注入（按独立日程持续投递，绝不等待前一条完成；
        # 瞬时突发不做逐条 Fiber.yield，防止零延迟对照组退化为闭环锁步串行）
        admitted_ids = [] of String
        rejected_ids = Set(String).new
        per_session_deepest = Hash(String, Int32).new(0)
        per_session_rejections = Hash(String, Int64).new(0_i64)
        receipts = Array(Tuple(PlannedE2EInjection, ::Sebas::Sessions::Scheduling::AdmissionReceipt, Float64)).new(planned.size)
        inject_times = [] of Float64
        deepest_queue_depth = 0
        max_schedule_lag_ms = 0.0

        inject_start = @monotonic_ms.call
        planned.each do |item|
          wait_slot(inject_start, item.scheduled_offset_ms)
          t_before = @monotonic_ms.call
          if item.scheduled_offset_ms > 0.0
            lag = E2EReconciler.pos_diff(item.scheduled_offset_ms, E2EReconciler.pos_diff(inject_start, t_before))
            max_schedule_lag_ms = lag if lag > max_schedule_lag_ms
          end
          receipt = registry.admit(item.envelope)
          t_after = @monotonic_ms.call
          admit_lat = E2EReconciler.pos_diff(t_before, t_after)
          receipts << {item, receipt, admit_lat}

          session_key = item.envelope.session_key
          case receipt.status
          when "accepted"
            admitted_ids << item.envelope.event_id
            inject_times << t_before
            depth = (receipt.queue_position || 0) + 1
            per_session_deepest[session_key] = depth if depth > per_session_deepest[session_key]
            deepest_queue_depth = depth if depth > deepest_queue_depth
          when "rejected"
            rejected_ids << item.envelope.event_id
            per_session_rejections[session_key] = per_session_rejections[session_key] + 1_i64
          end
        end
        inject_end = @monotonic_ms.call
        admission_duration_ms = E2EReconciler.pos_diff(inject_start, inject_end)

        settled_at_inject_end = tracker.settled_count - warmup_admitted
        in_flight_at_inject_end = Math.max(admitted_ids.size.to_i64 - settled_at_inject_end, 0_i64)

        # 阶段 3：排空（严格自最后一条注入完毕 inject_end 起算至全部批次合法 settle，§4.1）
        expected_total_settled = warmup_admitted + admitted_ids.size.to_i64
        drained = wait_drain(store, tracker, expected_total_settled, config.drain_timeout_ms)
        drain_end = @monotonic_ms.call
        drain_time_ms = E2EReconciler.pos_diff(inject_end, drain_end)

        # 排空计时结束后再执行重复投递探测与测试篡改钩子，避免污染 drain_time_ms
        dup_sent, dup_matched = run_duplicate_probes(registry, planned, admitted_ids, config.duplicate_probe_count)
        extra_post_drain_hook.try(&.call(store, registry))

        pool.shutdown
        rss_end, _ = E2EReconciler.sample_rss(config.rss_sampling)
        sqlite_db_end, sqlite_wal_end = E2EReconciler.sample_sqlite_sizes(db_path)

        # 阶段 4：汇总采样、分位、sustained 窗口与确定性对账
        build_final_result(
          config: config, store: store, provider: provider, stage_clock: stage_clock,
          tracker: tracker, receipts: receipts, admitted_ids: admitted_ids,
          rejected_ids: rejected_ids, per_session_deepest: per_session_deepest,
          per_session_rejections: per_session_rejections, deepest_queue_depth: deepest_queue_depth,
          warmup_admitted: warmup_admitted, warmup_drained: warmup_drained,
          warmup_done_db: warmup_done_db, warmup_failed_db: warmup_failed_db,
          generation_duration_ms: generation_duration_ms, warmup_duration_ms: warmup_duration_ms,
          admission_duration_ms: admission_duration_ms, drain_time_ms: drain_time_ms,
          inject_start: inject_start, inject_times: inject_times,
          in_flight_at_inject_end: in_flight_at_inject_end, max_schedule_lag_ms: max_schedule_lag_ms,
          dup_sent: dup_sent, dup_matched: dup_matched, drained: drained,
          rss_start: rss_start, rss_end: rss_end, rss_reason: rss_reason,
          sqlite_db_start: sqlite_db_start, sqlite_db_end: sqlite_db_end,
          sqlite_wal_start: sqlite_wal_start, sqlite_wal_end: sqlite_wal_end
        )
      end

      private def clean_sqlite_files(db_path : Path) : Nil
        [db_path.to_s, "#{db_path}-wal", "#{db_path}-shm"].each do |target|
          File.delete(target) if File.file?(target)
        end
      end

      # ---- turn 执行体（真实 AgentRuntime + FakeProvider）----

      private def handle_turn(store : ::Sebas::Platform::Store::Store,
                              registry : ::Sebas::Sessions::Scheduling::Registry,
                              runtime : AgentRuntime,
                              provider : Providers::FakeProvider,
                              executor : Tools::Executor,
                              tracker : E2ERunTracker,
                              job : Job) : Nil
        tracker.enter_turn
        begin
          started_ms = @monotonic_ms.call
          batch_id = job.payload.empty? ? "" : ::JSON.parse(job.payload)["batch_id"].as_s
          members = store.batch_inputs(batch_id)
          event_ids = members.map(&.event_id)
          first_input = members.first?
          content = first_input ? first_input.payload : ""

          store.append_transcript(job.session_key, "user", content)
          text = runtime.run(
            job.session_key,
            TurnContext.new(job.session_key, "turn:#{batch_id}", 1_i64),
            provider, executor,
            [Providers::Message.new("user", content)],
            nil, first_input.try(&.event_id) || ""
          )
          store.append_transcript(job.session_key, "assistant", text)
          finished_ms = @monotonic_ms.call

          failed_ids = if text.starts_with?("(provider error") || Providers::ErrorText.model_unavailable_reply?(text)
                         event_ids
                       else
                         [] of String
                       end
          tracker.inc_provider_error_turns unless failed_ids.empty?

          row = store.session_batch(batch_id)
          registry.batch_done(job.session_key, batch_id, failed_ids)
          settled_ms = @monotonic_ms.call
          tracker.record_turn_settled(job.session_key, batch_id, row.try(&.first_seq),
            started_ms, finished_ms, settled_ms)
        ensure
          tracker.leave_turn
          tracker.signal_settled
        end
      end

      # ---- 负载生成（独立段，确定性 seed）----

      private def build_policy(config : E2EConfig) : ::Sebas::Sessions::Scheduling::PolicySnapshot
        ::Sebas::Sessions::Scheduling::PolicySnapshot.new(
          "queue", 0_i64, 0_i64, 1_i64, config.max_batch_bytes,
          false, "session", 1_i64, config.max_pending_batches,
          config.max_pending_bytes, false, 300_i64, 16_i64, 30_000_i64
        )
      end

      private def generate_warmup_workload(config : E2EConfig) : Array(PlannedE2EInjection)
        count = config.effective_warmup_messages
        return [] of PlannedE2EInjection if count <= 0
        policy = build_policy(config)
        body = anonymous_body(config.message_bytes)
        Array(PlannedE2EInjection).new(count) do |idx|
          session_idx = idx % config.active_sessions
          session_key = E2EReconciler.session_key_for(session_idx)
          env = ::Sebas::Sessions::Scheduling::InputEnvelope.new(
            event_id: "#{config.run_id}:warmup:#{idx}",
            session_key: session_key,
            source: "bench",
            sender: "bench-driver",
            received_seq: 0_i64,
            received_at: "2026-12-03T00:00:00Z",
            source_occurred_at: nil,
            payload: "#{body}:sess#{session_idx}:evt-w#{idx}",
            policy_snapshot: policy
          )
          PlannedE2EInjection.new(env, 0.0, session_idx)
        end
      end

      private def generate_measured_workload(config : E2EConfig) : Array(PlannedE2EInjection)
        rng = E2EDeterministicRng.new(config.seed)
        policy = build_policy(config)
        body = anonymous_body(config.message_bytes)
        total = config.total_measured_messages

        Array(PlannedE2EInjection).new(total) do |idx|
          session_idx = pick_session_idx(config, idx, rng)
          session_key = E2EReconciler.session_key_for(session_idx)
          offset_ms = scheduled_offset_for(config, idx, total)
          env = ::Sebas::Sessions::Scheduling::InputEnvelope.new(
            event_id: "#{config.run_id}:evt:#{idx}",
            session_key: session_key,
            source: "bench",
            sender: "bench-driver",
            received_seq: 0_i64,
            received_at: "2026-12-03T00:00:00Z",
            source_occurred_at: nil,
            payload: "#{body}:sess#{session_idx}:evt#{idx}",
            policy_snapshot: policy
          )
          PlannedE2EInjection.new(env, offset_ms, session_idx)
        end
      end

      private def anonymous_body(message_bytes : Int32) : String
        prefix = "e2e-bench:"
        pad = Math.max(message_bytes - prefix.bytesize - 24, 0)
        prefix + ("x" * pad)
      end

      private def pick_session_idx(config : E2EConfig, idx : Int32, rng : E2EDeterministicRng) : Int32
        if config.distribution == "hot_session" && config.active_sessions > 1
          return 0 if rng.rand_int(10) < 8
          return 1 + rng.rand_int(config.active_sessions - 1)
        end
        idx % config.active_sessions
      end

      private def scheduled_offset_for(config : E2EConfig, idx : Int32, total : Int32) : Float64
        if config.mode == "sustained"
          return idx.to_f64 * (1000.0 / config.sustained_rate_msg_per_sec)
        end
        if config.injection_window_ms > 0 && total > 1
          return (config.injection_window_ms.to_f64 * idx.to_f64) / (total - 1).to_f64
        end
        0.0
      end

      # ---- 预热 / 排空 / 重投探测 ----

      private def run_warmup(config : E2EConfig,
                             registry : ::Sebas::Sessions::Scheduling::Registry,
                             tracker : E2ERunTracker,
                             warmup_plan : Array(PlannedE2EInjection)) : Tuple(Int64, Bool)
        return {0_i64, true} if warmup_plan.empty?
        admitted = 0_i64
        warmup_plan.each do |item|
          receipt = registry.admit(item.envelope)
          admitted += 1_i64 if receipt.status == "accepted"
        end
        deadline = @monotonic_ms.call + config.drain_timeout_ms.to_f64
        loop do
          break if tracker.settled_count >= admitted && tracker.current_concurrent == 0
          break if @monotonic_ms.call > deadline
          wait_for_drain_tick(tracker)
        end
        {admitted, tracker.settled_count >= admitted && tracker.current_concurrent == 0}
      end

      private def wait_slot(start_ms : Float64, offset_ms : Float64) : Nil
        return if offset_ms <= 0.0
        elapsed = @monotonic_ms.call - start_ms
        remaining = offset_ms - elapsed
        @sleep_fn.call(remaining.milliseconds) if remaining > 0.5
      end

      private def wait_drain(store : ::Sebas::Platform::Store::Store,
                             tracker : E2ERunTracker,
                             expected_total : Int64, timeout_ms : Int64) : Bool
        deadline = @monotonic_ms.call + timeout_ms.to_f64
        Fiber.yield
        loop do
          if tracker.settled_count >= expected_total && tracker.current_concurrent == 0
            settled = store.db.query_one(
              "SELECT COUNT(*) FROM session_batches WHERE status IN ('done', 'failed')", as: Int64
            )
            return true if settled >= expected_total
          end
          return false if @monotonic_ms.call > deadline
          wait_for_drain_tick(tracker)
        end
      end

      private def wait_for_drain_tick(tracker : E2ERunTracker) : Nil
        select
        when tracker.drain_channel.receive?
        when timeout(5.milliseconds)
        end
      end

      private def run_duplicate_probes(registry : ::Sebas::Sessions::Scheduling::Registry,
                                       planned : Array(PlannedE2EInjection),
                                       admitted_ids : Array(String),
                                       probe_count : Int32) : Tuple(Int32, Int32)
        return {0, 0} if probe_count <= 0 || admitted_ids.empty?
        by_id = planned.each_with_object({} of String => ::Sebas::Sessions::Scheduling::InputEnvelope) do |item, map|
          map[item.envelope.event_id] = item.envelope
        end
        sent = 0
        matched = 0
        Math.min(probe_count, admitted_ids.size).times do |idx|
          if env = by_id[admitted_ids[idx]]?
            sent += 1
            receipt = registry.admit(env)
            matched += 1 if receipt.status == "duplicate"
          end
        end
        {sent, matched}
      end

      # ---- 结果组装 ----

      private def build_final_result(config : E2EConfig,
                                     store : ::Sebas::Platform::Store::Store,
                                     provider : Providers::FakeProvider,
                                     stage_clock : ::Sebas::Sessions::Scheduling::StageClock,
                                     tracker : E2ERunTracker,
                                     receipts : Array(Tuple(PlannedE2EInjection, ::Sebas::Sessions::Scheduling::AdmissionReceipt, Float64)),
                                     admitted_ids : Array(String),
                                     rejected_ids : Set(String),
                                     per_session_deepest : Hash(String, Int32),
                                     per_session_rejections : Hash(String, Int64),
                                     deepest_queue_depth : Int32,
                                     warmup_admitted : Int64,
                                     warmup_drained : Bool,
                                     warmup_done_db : Int64,
                                     warmup_failed_db : Int64,
                                     generation_duration_ms : Float64,
                                     warmup_duration_ms : Float64,
                                     admission_duration_ms : Float64,
                                     drain_time_ms : Float64,
                                     inject_start : Float64,
                                     inject_times : Array(Float64),
                                     in_flight_at_inject_end : Int64,
                                     max_schedule_lag_ms : Float64,
                                     dup_sent : Int32,
                                     dup_matched : Int32,
                                     drained : Bool,
                                     rss_start : Float64?,
                                     rss_end : Float64?,
                                     rss_reason : String?,
                                     sqlite_db_start : Int64,
                                     sqlite_db_end : Int64,
                                     sqlite_wal_start : Int64,
                                     sqlite_wal_end : Int64) : E2EResult
        samples_by_batch = stage_clock.stage_samples.each_with_object({} of String => ::Sebas::Sessions::Scheduling::StageSample) do |sample, map|
          map[sample.batch_id] = sample
        end
        event_samples = build_event_samples(config, receipts, samples_by_batch, tracker.snapshot_timings)

        failures = stage_clock.failures.map { |failure| E2EFailure.new(failure.code, failure.stage, failure.message) }
        unless warmup_drained
          failures << E2EFailure.new("warmup_drain_timeout", "warmup",
            "预热排空超时（超过 #{config.drain_timeout_ms}ms）")
        end
        unless drained
          failures << E2EFailure.new("drain_timeout", "drain",
            "排空超时（超过 #{config.drain_timeout_ms}ms 仍有未终态批次）")
        end

        overall_peak = tracker.overall_peak_concurrency
        measured_peak = tracker.measured_peak_concurrency
        failures_before_reconcile = failures.size
        recon = E2EReconciler.reconcile_database(
          store: store, config: config, warmup_admitted: warmup_admitted,
          admitted_ids: admitted_ids, rejected_ids: rejected_ids,
          dispatched_batches: tracker.snapshot_dispatched,
          settle_order: tracker.snapshot_settle_order,
          provider_calls: provider.calls.to_i64,
          provider_error_turns: tracker.provider_error_count,
          observed_peak_concurrency: overall_peak,
          dup_sent: dup_sent, dup_matched: dup_matched,
          failures: failures, failures_before: failures_before_reconcile
        )

        admitted_count = admitted_ids.size.to_i64
        rejected_count = rejected_ids.size.to_i64
        measured_done = Math.max(recon.db_inputs_done - warmup_done_db, 0_i64)
        measured_failed = Math.max(recon.db_inputs_failed - warmup_failed_db, 0_i64)
        measured_settled = measured_done + measured_failed

        admit_pct = E2EReconciler.percentiles(event_samples.select(&.receipt_status.==("accepted")).map(&.admission_latency_ms))
        e2e_lats = event_samples.compact_map(&.end_to_end_ms)
        e2e_pct = E2EReconciler.percentiles(e2e_lats)
        pool_wait_pct = E2EReconciler.percentiles(event_samples.compact_map(&.pool_wait_ms))
        turn_exec_pct = E2EReconciler.percentiles(event_samples.compact_map(&.turn_exec_ms))

        measured = !e2e_lats.empty? && stage_clock.failures.empty?
        correctness = recon.passed && failures.empty?

        total_exec_ms = admission_duration_ms + drain_time_ms
        admit_tp = admission_duration_ms > 0.0 ? (admitted_count.to_f64 / (admission_duration_ms / 1000.0)) : nil
        comp_span_s = config.mode == "sustained" ? Math.max(total_exec_ms / 1000.0, config.duration_seconds.to_f64) : (total_exec_ms / 1000.0)
        comp_tp = comp_span_s > 0.0 ? (measured_settled.to_f64 / comp_span_s) : nil

        sustained_windows, sustained_rates = E2EReconciler.build_sustained_stats(
          config, inject_start, inject_times, tracker.snapshot_measured_settle_times,
          e2e_lats, admission_duration_ms, total_exec_ms, admitted_count, measured_settled,
          warmup_admitted, warmup_duration_ms
        )

        sqlite_total_start = sqlite_db_start + sqlite_wal_start
        sqlite_total_end = sqlite_db_end + sqlite_wal_end
        rss_delta = (rss_start && rss_end) ? E2EReconciler.round3(rss_end - rss_start) : nil

        provider_note = if config.provider_delay_ms.zero?
                          "zero-delay FakeProvider control (isolates Sebas Scheduler/Pool/Runtime/SQLite overhead)"
                        else
                          "fixed-delay FakeProvider (#{config.provider_delay_ms}ms/turn); fixed provider delay is NOT platform latency"
                        end

        E2EResult.new(
          run_id: config.run_id,
          scenario_id: config.scenario_id,
          mode: config.mode,
          measured: measured,
          correctness_passed: correctness,
          generation_duration_ms: E2EReconciler.round3(generation_duration_ms),
          warmup_duration_ms: E2EReconciler.round3(warmup_duration_ms),
          admission_duration_ms: E2EReconciler.round3(admission_duration_ms),
          admission_throughput_msg_per_sec: admit_tp.try { |val| E2EReconciler.round3(val) },
          drain_time_ms: E2EReconciler.round3(drain_time_ms),
          throughput_msg_per_sec: comp_tp.try { |val| E2EReconciler.round3(val) },
          admitted: admitted_count,
          completed: measured_done,
          failed: measured_failed,
          rejected: rejected_count,
          duplicates: dup_matched.to_i64,
          errors: measured_failed + failures.size.to_i64,
          in_flight_at_inject_end: in_flight_at_inject_end,
          max_schedule_lag_ms: E2EReconciler.round3(max_schedule_lag_ms),
          provider_profile: ProviderProfile.new(
            provider: "fake",
            provider_delay_ms: config.provider_delay_ms,
            zero_delay_control: config.provider_delay_ms.zero?,
            failure_every: config.failure_every,
            controlled_failure_supported: true,
            provider_calls_total: provider.calls,
            note: provider_note
          ),
          pool: PoolMetrics.new(
            max_concurrency_limit: config.pool_max_concurrency,
            observed_max_concurrency: measured_peak,
            concurrency_within_limit: overall_peak <= config.pool_max_concurrency,
            deepest_queue_depth: deepest_queue_depth,
            per_session_deepest_queue: per_session_deepest,
            per_session_rejections: per_session_rejections,
            pool_wait_ms: pool_wait_pct,
            turn_exec_ms: turn_exec_pct
          ),
          resources: ResourceSamples.new(
            rss_start_mb: rss_start.try { |val| E2EReconciler.round3(val) },
            rss_end_mb: rss_end.try { |val| E2EReconciler.round3(val) },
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
          sustained_windows: sustained_windows,
          sustained_rates: sustained_rates,
          admission_latency_ms: admit_pct,
          latency_ms: e2e_pct,
          reconciliation: recon,
          measurement: stage_clock.measurement_projection,
          failures: failures,
          event_samples: event_samples
        )
      end

      private def build_event_samples(config : E2EConfig,
                                      receipts : Array(Tuple(PlannedE2EInjection, ::Sebas::Sessions::Scheduling::AdmissionReceipt, Float64)),
                                      samples_by_batch : Hash(String, ::Sebas::Sessions::Scheduling::StageSample),
                                      timings : Hash(String, TurnTiming)) : Array(E2EEventSample)
        receipts.map do |item, receipt, admit_lat|
          stage = receipt.batch_id.empty? ? nil : samples_by_batch[receipt.batch_id]?
          timing = receipt.batch_id.empty? ? nil : timings[receipt.batch_id]?
          disp = stage.try(&.dispatched_monotonic_ms)
          pool_wait = (disp && timing) ? E2EReconciler.round3(E2EReconciler.pos_diff(disp, timing.started_ms)) : nil
          turn_exec = timing ? E2EReconciler.round3(E2EReconciler.pos_diff(timing.started_ms, timing.finished_ms)) : nil

          E2EEventSample.new(
            run_id: config.run_id,
            scenario_id: config.scenario_id,
            event_id: item.envelope.event_id,
            session_key: item.envelope.session_key,
            batch_id: receipt.batch_id,
            attempt: stage.try(&.attempt) || 0,
            receipt_status: receipt.status,
            outcome: stage.try(&.outcome) || receipt.status,
            queue_position: receipt.queue_position,
            scheduled_offset_ms: E2EReconciler.round3(item.scheduled_offset_ms),
            admitted_monotonic_ms: stage.try(&.admitted_monotonic_ms).try { |val| E2EReconciler.round3(val) },
            dispatched_monotonic_ms: disp.try { |val| E2EReconciler.round3(val) },
            settled_monotonic_ms: stage.try(&.settled_monotonic_ms).try { |val| E2EReconciler.round3(val) },
            admission_latency_ms: E2EReconciler.round3(admit_lat),
            pool_wait_ms: pool_wait,
            turn_exec_ms: turn_exec,
            end_to_end_ms: stage.try(&.end_to_end_ms).try { |val| E2EReconciler.round3(val) }
          )
        end
      end
    end
  end
end
