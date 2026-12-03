require "file_utils"
require "json"
require "../platform/store/store"
require "../log"
require "./pool"
require "./runtime"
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
# - open-loop 注入按独立日程进行，绝不随完成速度降载（§4.4）；
# - 同会话保序（per-session 串行 worker 结构保证 + settle 顺序断言）、
#   跨会话零串扰（SQLite 成员核对 + transcript 标记扫描）；
# - Pool max_concurrency 上限可证（并发计数器采样 ≤ 上限）；
# - 结束时全部批次合法 settle 为 done/failed，零遗留 running/pending；
# - 副作用与执行次数精确对账（provider.calls == 批次总数，transcripts == 批次总数×2）；
# - 受控失败经 FakeProvider#failure_every 显式实现并校验 failed 终态对账；
# - 零延迟对照与固定延迟显式区隔，不把固定 provider 延迟称为平台性能；
# - 隐私：注入内容仅为匿名基准标记，不含真实用户消息。
module Sebas
  module Agents
    # 端到端场景配置（对齐 bench/schema/run-config-v1.schema.json 字段语义）
    record E2EConfig,
      run_id : String,
      scenario_id : String = "e2e-burst-v1",
      mode : String = "burst", # burst | sustained
      seed : Int64 = 42_i64,
      sessions : Int32 = 4,
      active_sessions : Int32 = 4,
      burst_size : Int32 = 40,                    # burst 模式总消息数
      injection_window_ms : Int64 = 0_i64,        # burst 注入窗口（0 = 立即突发）
      sustained_rate_msg_per_sec : Float64 = 5.0, # sustained 总到达率（msg/s）
      duration_seconds : Int64 = 10_i64,          # sustained 测量窗时长（秒）
      warmup_seconds : Int64 = 0_i64,             # sustained 预热时长（秒，测量窗外）
      warmup_messages : Int32? = nil,             # 可选显式预热消息数（覆盖 warmup_seconds）
      distribution : String = "uniform_burst",    # uniform_burst | steady_rate | hot_session
      message_bytes : Int32 = 256,
      pool_max_concurrency : Int32 = 2,
      pool_session_queue_capacity : Int32 = 16,
      max_pending_batches : Int64 = 64_i64,
      max_pending_bytes : Int64 = 1_048_576_i64,
      max_batch_bytes : Int64 = 65_536_i64,
      provider_delay_ms : Int64 = 0_i64, # 0 = 零延迟对照组
      failure_every : Int32? = nil,      # FakeProvider 受控失败周期（nil = 关闭）
      duplicate_probe_count : Int32 = 0,
      expect_capacity_rejections : Bool = false,
      drain_timeout_ms : Int64 = 30_000_i64,
      rss_sampling : Bool = true do
      def validate! : Nil
        raise ArgumentError.new("run_id 不能为空") if run_id.strip.empty?
        raise ArgumentError.new("scenario_id 不能为空") if scenario_id.strip.empty?
        raise ArgumentError.new("mode 仅支持 burst / sustained") unless {"burst", "sustained"}.includes?(mode)
        raise ArgumentError.new("sessions 必须为正整数") unless sessions > 0
        raise ArgumentError.new("active_sessions 须在 1..sessions 范围内") unless active_sessions >= 1 && active_sessions <= sessions
        validate_workload_params!
        validate_limits!
      end

      def effective_warmup_messages : Int32
        return 0 if mode != "sustained"
        if explicit = warmup_messages
          return explicit
        end
        return 0 if warmup_seconds <= 0
        count = (sustained_rate_msg_per_sec * warmup_seconds.to_f64).round.to_i
        count > 0 ? count : 1
      end

      def total_measured_messages : Int32
        return burst_size if mode == "burst"
        count = (sustained_rate_msg_per_sec * duration_seconds.to_f64).round.to_i
        count > 0 ? count : 1
      end

      private def validate_workload_params! : Nil
        if mode == "burst"
          raise ArgumentError.new("burst_size 必须为正整数（burst 模式）") unless burst_size > 0
        else
          raise ArgumentError.new("sustained_rate_msg_per_sec 必须为正（sustained 模式）") unless sustained_rate_msg_per_sec > 0.0
          raise ArgumentError.new("duration_seconds 必须为正整数（sustained 模式）") unless duration_seconds > 0
        end
        unless {"uniform_burst", "steady_rate", "hot_session"}.includes?(distribution)
          raise ArgumentError.new("不支持的 distribution=#{distribution}")
        end
      end

      private def validate_limits! : Nil
        raise ArgumentError.new("message_bytes 必须为非负整数") if message_bytes < 0
        raise ArgumentError.new("injection_window_ms 必须为非负整数") if injection_window_ms < 0
        raise ArgumentError.new("warmup_seconds 必须为非负整数") if warmup_seconds < 0
        if (explicit = warmup_messages) && explicit < 0
          raise ArgumentError.new("warmup_messages 必须为非负整数")
        end
        validate_capacity_and_provider!
      end

      private def validate_capacity_and_provider! : Nil
        raise ArgumentError.new("pool_max_concurrency 必须为正整数") unless pool_max_concurrency > 0
        raise ArgumentError.new("pool_session_queue_capacity 必须为正整数") unless pool_session_queue_capacity > 0
        raise ArgumentError.new("max_pending_batches 必须为正整数") unless max_pending_batches > 0
        raise ArgumentError.new("max_pending_bytes 必须为正整数") unless max_pending_bytes > 0
        raise ArgumentError.new("provider_delay_ms 必须为非负整数") if provider_delay_ms < 0
        if (every = failure_every) && every <= 0
          raise ArgumentError.new("failure_every 必须为正整数或 nil")
        end
        raise ArgumentError.new("duplicate_probe_count 必须为非负整数") if duplicate_probe_count < 0
      end
    end

    # 逐事件匿名采样（供固定基准机仓库外 events.jsonl 原子落盘，不含真实用户消息）
    record E2EEventSample,
      run_id : String,
      scenario_id : String,
      event_id : String,
      session_key : String,
      batch_id : String,
      attempt : Int32,
      receipt_status : String,
      outcome : String,
      queue_position : Int32?,
      scheduled_offset_ms : Float64,
      admitted_monotonic_ms : Float64?,
      dispatched_monotonic_ms : Float64?,
      settled_monotonic_ms : Float64?,
      admission_latency_ms : Float64,
      pool_wait_ms : Float64?,
      turn_exec_ms : Float64?,
      end_to_end_ms : Float64? do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "run_id", run_id
          json.field "scenario_id", scenario_id
          json.field "event_id", event_id
          json.field "session_key", session_key
          json.field "batch_id", batch_id
          json.field "attempt", attempt
          json.field "receipt_status", receipt_status
          json.field "outcome", outcome
          json.field "queue_position", queue_position
          json.field "scheduled_offset_ms", scheduled_offset_ms
          json.field "admitted_monotonic_ms", admitted_monotonic_ms
          json.field "dispatched_monotonic_ms", dispatched_monotonic_ms
          json.field "settled_monotonic_ms", settled_monotonic_ms
          json.field "admission_latency_ms", admission_latency_ms
          json.field "pool_wait_ms", pool_wait_ms
          json.field "turn_exec_ms", turn_exec_ms
          json.field "end_to_end_ms", end_to_end_ms
        end
      end
    end

    # 分位延迟（严格单调非降，无实测则全 nil）
    record E2ELatencyPercentiles, p50 : Float64?, p95 : Float64?, p99 : Float64?, max : Float64? do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "p50", p50
          json.field "p95", p95
          json.field "p99", p99
          json.field "max", max
        end
      end
    end

    # 正确性失败项（对齐 bench/schema/result-v1.schema.json failures 元素）
    record E2EFailure, code : String, stage : String, message : String, count : Int64? = nil do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "code", code
          json.field "stage", stage
          json.field "message", message
          if cnt = count
            json.field "count", cnt
          end
        end
      end
    end

    # sustained 秒级窗口（每秒注入/完成计数与窗口末在途积压）
    record WindowBucket, second : Int32, injected : Int32, completed : Int32, backlog_end : Int32 do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "second", second
          json.field "injected", injected
          json.field "completed", completed
          json.field "backlog_end", backlog_end
        end
      end
    end

    # FakeProvider 配置画像（显式区隔零延迟对照与固定延迟，不把固定延迟称为平台性能）
    record ProviderProfile,
      provider : String,
      provider_delay_ms : Int64,
      zero_delay_control : Bool,
      failure_every : Int32?,
      controlled_failure_supported : Bool,
      provider_calls_total : Int32,
      note : String do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "provider", provider
          json.field "provider_delay_ms", provider_delay_ms
          json.field "zero_delay_control", zero_delay_control
          json.field "failure_every", failure_every
          json.field "controlled_failure_supported", controlled_failure_supported
          json.field "provider_calls_total", provider_calls_total
          json.field "note", note
        end
      end
    end

    # Pool 并发与每会话队列观测
    record PoolMetrics,
      max_concurrency_limit : Int32,
      observed_max_concurrency : Int32,
      concurrency_within_limit : Bool,
      deepest_queue_depth : Int32,
      per_session_deepest_queue : Hash(String, Int32),
      per_session_rejections : Hash(String, Int64),
      pool_wait_ms : E2ELatencyPercentiles,
      turn_exec_ms : E2ELatencyPercentiles do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "max_concurrency_limit", max_concurrency_limit
          json.field "observed_max_concurrency", observed_max_concurrency
          json.field "concurrency_within_limit", concurrency_within_limit
          json.field "deepest_queue_depth", deepest_queue_depth
          json.field "per_session_deepest_queue", per_session_deepest_queue
          json.field "per_session_rejections", per_session_rejections
          json.field "pool_wait_ms", pool_wait_ms
          json.field "turn_exec_ms", turn_exec_ms
        end
      end
    end

    # 资源采样（RSS 与 SQLite 主库 + WAL 尺寸变化；平台取不到 RSS 必写 null + 原因）
    record ResourceSamples,
      rss_start_mb : Float64?,
      rss_end_mb : Float64?,
      rss_delta_mb : Float64?,
      rss_missing_reason : String?,
      sqlite_db_start_bytes : Int64,
      sqlite_db_end_bytes : Int64,
      sqlite_wal_start_bytes : Int64,
      sqlite_wal_end_bytes : Int64,
      sqlite_total_start_bytes : Int64,
      sqlite_total_end_bytes : Int64,
      sqlite_delta_bytes : Int64 do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "rss_start_mb", rss_start_mb
          json.field "rss_end_mb", rss_end_mb
          json.field "rss_delta_mb", rss_delta_mb
          if reason = rss_missing_reason
            json.field "rss_missing_reason", reason
          end
          json.field "sqlite_db_start_bytes", sqlite_db_start_bytes
          json.field "sqlite_db_end_bytes", sqlite_db_end_bytes
          json.field "sqlite_wal_start_bytes", sqlite_wal_start_bytes
          json.field "sqlite_wal_end_bytes", sqlite_wal_end_bytes
          json.field "sqlite_total_start_bytes", sqlite_total_start_bytes
          json.field "sqlite_total_end_bytes", sqlite_total_end_bytes
          json.field "sqlite_delta_bytes", sqlite_delta_bytes
        end
      end
    end

    # 确定性对账（§6：消息/批次/副作用/并发上限/保序/串扰/错误终态全部对账）
    record E2EReconciliation,
      warmup_admitted : Int64,
      db_inputs_total : Int64,
      db_inputs_done : Int64,
      db_inputs_failed : Int64,
      db_batches_total : Int64,
      db_batches_done : Int64,
      db_batches_failed : Int64,
      db_batches_running : Int64,
      db_batches_pending : Int64,
      db_batches_with_stage_clocks : Int64,
      db_members_total : Int64,
      db_transcripts_total : Int64,
      provider_calls_total : Int64,
      expected_controlled_failures : Int64,
      provider_error_turns : Int64,
      orphan_empty_batches : Int64,
      cross_session_mismatches : Int64,
      ordering_violations : Int64,
      crosstalk_transcripts : Int64,
      rejected_executed_count : Int64,
      duplicate_probes_sent : Int32,
      duplicate_probes_matched : Int32,
      passed : Bool do
      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "warmup_admitted", warmup_admitted
          json.field "db_inputs_total", db_inputs_total
          json.field "db_inputs_done", db_inputs_done
          json.field "db_inputs_failed", db_inputs_failed
          json.field "db_batches_total", db_batches_total
          json.field "db_batches_done", db_batches_done
          json.field "db_batches_failed", db_batches_failed
          json.field "db_batches_running", db_batches_running
          json.field "db_batches_pending", db_batches_pending
          json.field "db_batches_with_stage_clocks", db_batches_with_stage_clocks
          json.field "db_members_total", db_members_total
          json.field "db_transcripts_total", db_transcripts_total
          json.field "provider_calls_total", provider_calls_total
          json.field "expected_controlled_failures", expected_controlled_failures
          json.field "provider_error_turns", provider_error_turns
          json.field "orphan_empty_batches", orphan_empty_batches
          json.field "cross_session_mismatches", cross_session_mismatches
          json.field "ordering_violations", ordering_violations
          json.field "crosstalk_transcripts", crosstalk_transcripts
          json.field "rejected_executed_count", rejected_executed_count
          json.field "duplicate_probes_sent", duplicate_probes_sent
          json.field "duplicate_probes_matched", duplicate_probes_matched
          json.field "passed", passed
        end
      end
    end

    # 单次端到端运行产出
    record E2EResult,
      run_id : String,
      scenario_id : String,
      mode : String,
      measured : Bool,
      correctness_passed : Bool,
      generation_duration_ms : Float64,
      warmup_duration_ms : Float64,
      admission_duration_ms : Float64,
      admission_throughput_msg_per_sec : Float64?,
      drain_time_ms : Float64,
      throughput_msg_per_sec : Float64?,
      admitted : Int64,
      completed : Int64,
      failed : Int64,
      rejected : Int64,
      duplicates : Int64,
      errors : Int64,
      in_flight_at_inject_end : Int64,
      max_schedule_lag_ms : Float64,
      provider_profile : ProviderProfile,
      pool : PoolMetrics,
      resources : ResourceSamples,
      sustained_windows : Array(WindowBucket),
      sustained_rates : Hash(String, ::JSON::Any),
      admission_latency_ms : E2ELatencyPercentiles,
      latency_ms : E2ELatencyPercentiles,
      reconciliation : E2EReconciliation,
      measurement : Hash(String, ::JSON::Any),
      failures : Array(E2EFailure),
      event_samples : Array(E2EEventSample) do
      # 对齐 bench/schema/result-v1.schema.json 的 summary 块
      def summary_hash : Hash(String, ::JSON::Any)
        {
          "measured"               => ::JSON::Any.new(measured),
          "correctness_passed"     => ::JSON::Any.new(correctness_passed),
          "admitted"               => ::JSON::Any.new(admitted),
          "completed"              => ::JSON::Any.new(completed),
          "rejected"               => ::JSON::Any.new(rejected),
          "errors"                 => ::JSON::Any.new(errors),
          "drain_time_ms"          => ::JSON::Any.new(drain_time_ms),
          "throughput_msg_per_sec" => throughput_msg_per_sec ? ::JSON::Any.new(throughput_msg_per_sec.as(Float64)) : ::JSON::Any.new(nil),
          "latency_ms"             => ::JSON.parse(latency_ms.to_json),
        }
      end

      def events_jsonl : String
        String.build do |io|
          event_samples.each do |sample|
            sample.to_json(io)
            io << '\n'
          end
        end
      end

      def to_json(json : ::JSON::Builder) : Nil
        json.object do
          json.field "run_id", run_id
          json.field "scenario_id", scenario_id
          json.field "mode", mode
          json.field "measurement", measurement
          json.field "summary", summary_hash
          json.field "failures", failures
          json.field "provider_profile", provider_profile
          json.field "phases" do
            json.object do
              json.field "generation_duration_ms", generation_duration_ms
              json.field "warmup_duration_ms", warmup_duration_ms
              json.field "admission_duration_ms", admission_duration_ms
              json.field "admission_throughput_msg_per_sec", admission_throughput_msg_per_sec
              json.field "drain_time_ms", drain_time_ms
              json.field "in_flight_at_inject_end", in_flight_at_inject_end
              json.field "max_schedule_lag_ms", max_schedule_lag_ms
              json.field "admitted", admitted
              json.field "completed", completed
              json.field "failed", failed
              json.field "rejected", rejected
              json.field "duplicates", duplicates
              json.field "admission_latency_ms", admission_latency_ms
              json.field "latency_ms", latency_ms
            end
          end
          json.field "pool", pool
          json.field "resources", resources
          json.field "sustained_windows", sustained_windows
          json.field "sustained_rates", sustained_rates
          json.field "reconciliation", reconciliation
        end
      end
    end

    # 确定性 LCG 伪随机源（同 seed 跨平台恒同输出）
    private class E2EDeterministicRng
      @state : UInt64

      def initialize(seed : Int64)
        @state = seed.to_u64! &* 6364136223846793005_u64 &+ 1442695040888963407_u64
      end

      def next_u64 : UInt64
        @state = @state &* 6364136223846793005_u64 &+ 1442695040888963407_u64
        @state
      end

      def rand_int(bound : Int32) : Int32
        return 0 if bound <= 1
        ((next_u64 >> 16) % bound.to_u64).to_i32
      end
    end

    private record PlannedE2EInjection,
      envelope : ::Sebas::Sessions::Scheduling::InputEnvelope,
      scheduled_offset_ms : Float64,
      session_idx : Int32

    private record TurnTiming, started_ms : Float64, finished_ms : Float64, settled_ms : Float64

    # 端到端运行期共享观测态（每次 run_with_store 独立实例，互不串态）
    # 注意：Crystal Atomic(T) 为值语义 struct，所有原子操作必须在类内直接作用于 @ivar，
    # 不得经由 getter 或局部变量副本调用。
    private class E2ERunTracker
      @concurrent = Atomic(Int32).new(0)
      @max_concurrent = Atomic(Int32).new(0)
      @warmup_max_concurrent = Atomic(Int32).new(0)
      @settled_total = Atomic(Int64).new(0_i64)
      @provider_error_turns = Atomic(Int64).new(0_i64)
      @mutex = Mutex.new
      @dispatched_batches = Set(String).new
      @settle_order = Hash(String, Array(Int64)).new
      @turn_timings = Hash(String, TurnTiming).new
      @measured_settle_times = [] of Float64
      property? measuring : Bool = false

      def enter_turn : Nil
        now_c = @concurrent.add(1) + 1
        if @measuring
          loop do
            prev = @max_concurrent.get
            break if now_c <= prev
            _, ok = @max_concurrent.compare_and_set(prev, now_c)
            break if ok
          end
        else
          loop do
            prev = @warmup_max_concurrent.get
            break if now_c <= prev
            _, ok = @warmup_max_concurrent.compare_and_set(prev, now_c)
            break if ok
          end
        end
      end

      def leave_turn : Nil
        @concurrent.add(-1)
      end

      def current_concurrent : Int32
        @concurrent.get
      end

      def settled_count : Int64
        @settled_total.get
      end

      def inc_provider_error_turns : Nil
        @provider_error_turns.add(1_i64)
      end

      def provider_error_count : Int64
        @provider_error_turns.get
      end

      def record_dispatch(batch_id : String) : Nil
        @mutex.synchronize { @dispatched_batches << batch_id }
      end

      def record_turn_settled(session_key : String, batch_id : String, first_seq : Int64?,
                              started_ms : Float64, finished_ms : Float64, settled_ms : Float64) : Nil
        @mutex.synchronize do
          if seq = first_seq
            (@settle_order[session_key] ||= Array(Int64).new) << seq
          end
          if @measuring
            @turn_timings[batch_id] = TurnTiming.new(started_ms, finished_ms, settled_ms)
            @measured_settle_times << settled_ms
          end
        end
        @settled_total.add(1_i64)
      end

      def snapshot_settle_order : Hash(String, Array(Int64))
        @mutex.synchronize do
          result = Hash(String, Array(Int64)).new
          @settle_order.each { |key, seqs| result[key] = seqs.dup }
          result
        end
      end

      def snapshot_dispatched : Set(String)
        @mutex.synchronize { @dispatched_batches.dup }
      end

      def snapshot_timings : Hash(String, TurnTiming)
        @mutex.synchronize { @turn_timings.dup }
      end

      def snapshot_measured_settle_times : Array(Float64)
        @mutex.synchronize { @measured_settle_times.dup }
      end

      def measured_peak_concurrency : Int32
        @max_concurrent.get
      end

      def overall_peak_concurrency : Int32
        Math.max(@max_concurrent.get, @warmup_max_concurrent.get)
      end
    end

    # 端到端基线执行器（真实 Scheduler + Pool + AgentRuntime + FakeProvider + Store）
    class E2EHarness
      @monotonic_ms : (-> Float64)
      @sleep_fn : (Time::Span -> Nil)

      def initialize(monotonic_ms : (-> Float64)? = nil, sleep_fn : (Time::Span -> Nil)? = nil)
        @monotonic_ms = monotonic_ms || ::Sebas::Sessions::Scheduling::StageClock.default_clock
        @sleep_fn = sleep_fn || ->(span : Time::Span) { ::sleep(span) }
      end

      def run(config : E2EConfig, db_path : Path,
              extra_post_drain_hook : (::Sebas::Platform::Store::Store, ::Sebas::Sessions::Scheduling::Registry -> Nil)? = nil) : E2EResult
        config.validate!
        FileUtils.rm_rf(db_path.dirname) if File.exists?(db_path)
        Dir.mkdir_p(db_path.dirname)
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
        generation_duration_ms = pos_diff(gen_start, gen_end)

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

        rss_start, rss_reason = sample_rss(config.rss_sampling)
        sqlite_db_start, sqlite_wal_start = sample_sqlite_sizes(db_path)

        # 预热阶段（仅 sustained 且配置预热时执行；测量窗外完全排空，不计入测量吞吐与分位）
        warmup_start = @monotonic_ms.call
        warmup_admitted, warmup_drained = run_warmup(config, registry, tracker, warmup_plan)
        warmup_end = @monotonic_ms.call
        warmup_duration_ms = pos_diff(warmup_start, warmup_end)
        warmup_done_db = store.db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'done'", as: Int64)
        warmup_failed_db = store.db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'failed'", as: Int64)

        # 预热排空后挂载 StageClock 并开启测量态：保证 measurement 仅统计测量窗事件
        stage_clock = ::Sebas::Sessions::Scheduling::StageClock.new(
          config.run_id, config.scenario_id, clock: @monotonic_ms
        )
        registry.stage_clock = stage_clock
        tracker.measuring = true

        # 阶段 2：open-loop 注入（按独立日程持续投递，绝不等待前一条完成）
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
            lag = pos_diff(item.scheduled_offset_ms, pos_diff(inject_start, t_before))
            max_schedule_lag_ms = lag if lag > max_schedule_lag_ms
          end
          receipt = registry.admit(item.envelope)
          t_after = @monotonic_ms.call
          admit_lat = pos_diff(t_before, t_after)
          receipts << {item, receipt, admit_lat}

          session_key = item.envelope.session_key
          case receipt.status
          when "accepted"
            admitted_ids << item.envelope.event_id
            inject_times << t_after
            depth = (receipt.queue_position || 0) + 1
            per_session_deepest[session_key] = depth if depth > per_session_deepest[session_key]
            deepest_queue_depth = depth if depth > deepest_queue_depth
          when "rejected"
            rejected_ids << item.envelope.event_id
            per_session_rejections[session_key] = per_session_rejections[session_key] + 1_i64
          end
          Fiber.yield
        end
        inject_end = @monotonic_ms.call
        admission_duration_ms = pos_diff(inject_start, inject_end)

        settled_at_inject_end = tracker.settled_count - warmup_admitted
        in_flight_at_inject_end = Math.max(admitted_ids.size.to_i64 - settled_at_inject_end, 0_i64)

        # 可选重复投递探测（同 event_id 重投必须返回 duplicate，零额外落库/执行/副作用）
        dup_sent, dup_matched = run_duplicate_probes(registry, planned, admitted_ids, config.duplicate_probe_count)

        # 阶段 3：排空（从最后一条注入完毕等待全部批次合法 settle 到终态且观测态齐备）
        expected_total_settled = warmup_admitted + admitted_ids.size.to_i64
        drain_start = @monotonic_ms.call
        drained = wait_drain(store, tracker, expected_total_settled, config.drain_timeout_ms)
        extra_post_drain_hook.try(&.call(store, registry))
        drain_end = @monotonic_ms.call
        drain_time_ms = pos_diff(drain_start, drain_end)

        pool.shutdown
        rss_end, _ = sample_rss(config.rss_sampling)
        sqlite_db_end, sqlite_wal_end = sample_sqlite_sizes(db_path)

        # 阶段 4：汇总采样、分位、sustained 窗口与确定性对账
        build_final_result(
          config: config,
          store: store,
          provider: provider,
          stage_clock: stage_clock,
          tracker: tracker,
          receipts: receipts,
          admitted_ids: admitted_ids,
          rejected_ids: rejected_ids,
          per_session_deepest: per_session_deepest,
          per_session_rejections: per_session_rejections,
          deepest_queue_depth: deepest_queue_depth,
          warmup_admitted: warmup_admitted,
          warmup_drained: warmup_drained,
          warmup_done_db: warmup_done_db,
          warmup_failed_db: warmup_failed_db,
          generation_duration_ms: generation_duration_ms,
          warmup_duration_ms: warmup_duration_ms,
          admission_duration_ms: admission_duration_ms,
          drain_time_ms: drain_time_ms,
          inject_start: inject_start,
          inject_times: inject_times,
          in_flight_at_inject_end: in_flight_at_inject_end,
          max_schedule_lag_ms: max_schedule_lag_ms,
          dup_sent: dup_sent,
          dup_matched: dup_matched,
          drained: drained,
          rss_start: rss_start,
          rss_end: rss_end,
          rss_reason: rss_reason,
          sqlite_db_start: sqlite_db_start,
          sqlite_db_end: sqlite_db_end,
          sqlite_wal_start: sqlite_wal_start,
          sqlite_wal_end: sqlite_wal_end
        )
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

          failed_ids = text.starts_with?("(provider error") ? event_ids : [] of String
          tracker.inc_provider_error_turns unless failed_ids.empty?

          row = store.session_batch(batch_id)
          registry.batch_done(job.session_key, batch_id, failed_ids)
          settled_ms = @monotonic_ms.call
          tracker.record_turn_settled(job.session_key, batch_id, row.try(&.first_seq),
            started_ms, finished_ms, settled_ms)
        ensure
          tracker.leave_turn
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
          session_key = session_key_for(session_idx)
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
          session_key = session_key_for(session_idx)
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

      private def session_key_for(session_idx : Int32) : String
        Agents.session_key("bench", "acc0", "local", "sess-#{session_idx}")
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

      # ---- 预热 / 等待 / 重投探测 ----

      private def run_warmup(config : E2EConfig,
                             registry : ::Sebas::Sessions::Scheduling::Registry,
                             tracker : E2ERunTracker,
                             warmup_plan : Array(PlannedE2EInjection)) : Tuple(Int64, Bool)
        return {0_i64, true} if warmup_plan.empty?
        admitted = 0_i64
        warmup_plan.each do |item|
          receipt = registry.admit(item.envelope)
          admitted += 1_i64 if receipt.status == "accepted"
          Fiber.yield
        end
        deadline = @monotonic_ms.call + config.drain_timeout_ms.to_f64
        while (tracker.settled_count < admitted || tracker.current_concurrent > 0) && @monotonic_ms.call <= deadline
          @sleep_fn.call(5.milliseconds)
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
        loop do
          settled = store.db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE status IN ('done', 'failed')", as: Int64
          )
          if settled >= expected_total && tracker.settled_count >= expected_total && tracker.current_concurrent == 0
            return true
          end
          return false if @monotonic_ms.call > deadline
          @sleep_fn.call(5.milliseconds)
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

      # ---- 最终结果组装与确定性对账 ----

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
        timings = tracker.snapshot_timings
        event_samples = build_event_samples(config, receipts, samples_by_batch, timings)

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
        recon = reconcile_database(
          store: store,
          config: config,
          warmup_admitted: warmup_admitted,
          admitted_ids: admitted_ids,
          rejected_ids: rejected_ids,
          dispatched_batches: tracker.snapshot_dispatched,
          settle_order: tracker.snapshot_settle_order,
          provider_calls: provider.calls.to_i64,
          provider_error_turns: tracker.provider_error_count,
          observed_peak_concurrency: overall_peak,
          dup_sent: dup_sent,
          dup_matched: dup_matched,
          failures: failures,
          failures_before: failures_before_reconcile
        )

        admitted_count = admitted_ids.size.to_i64
        rejected_count = rejected_ids.size.to_i64
        measured_done = Math.max(recon.db_inputs_done - warmup_done_db, 0_i64)
        measured_failed = Math.max(recon.db_inputs_failed - warmup_failed_db, 0_i64)
        measured_settled = measured_done + measured_failed

        admit_pct = percentiles(event_samples.select(&.receipt_status.==("accepted")).map(&.admission_latency_ms))
        e2e_lats = event_samples.compact_map(&.end_to_end_ms)
        e2e_pct = percentiles(e2e_lats)
        pool_wait_pct = percentiles(event_samples.compact_map(&.pool_wait_ms))
        turn_exec_pct = percentiles(event_samples.compact_map(&.turn_exec_ms))

        measured = !e2e_lats.empty? && stage_clock.failures.empty?
        correctness = recon.passed && failures.empty?

        total_exec_ms = admission_duration_ms + drain_time_ms
        admit_tp = admission_duration_ms > 0.0 ? (admitted_count.to_f64 / (admission_duration_ms / 1000.0)) : nil
        comp_span_s = if config.mode == "sustained"
                        Math.max(total_exec_ms / 1000.0, config.duration_seconds.to_f64)
                      else
                        total_exec_ms / 1000.0
                      end
        comp_tp = comp_span_s > 0.0 ? (measured_settled.to_f64 / comp_span_s) : nil

        sustained_windows, sustained_rates = build_sustained_stats(
          config, inject_start, inject_times, tracker.snapshot_measured_settle_times,
          e2e_lats, admission_duration_ms, total_exec_ms, admitted_count, measured_settled,
          warmup_admitted, warmup_duration_ms
        )

        sqlite_total_start = sqlite_db_start + sqlite_wal_start
        sqlite_total_end = sqlite_db_end + sqlite_wal_end
        rss_delta = (rss_start && rss_end) ? round3(rss_end - rss_start) : nil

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
          generation_duration_ms: round3(generation_duration_ms),
          warmup_duration_ms: round3(warmup_duration_ms),
          admission_duration_ms: round3(admission_duration_ms),
          admission_throughput_msg_per_sec: admit_tp.try { |val| round3(val) },
          drain_time_ms: round3(drain_time_ms),
          throughput_msg_per_sec: comp_tp.try { |val| round3(val) },
          admitted: admitted_count,
          completed: measured_done,
          failed: measured_failed,
          rejected: rejected_count,
          duplicates: dup_matched.to_i64,
          errors: measured_failed + failures.size.to_i64,
          in_flight_at_inject_end: in_flight_at_inject_end,
          max_schedule_lag_ms: round3(max_schedule_lag_ms),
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
            rss_start_mb: rss_start.try { |val| round3(val) },
            rss_end_mb: rss_end.try { |val| round3(val) },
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

      private def build_sustained_stats(config : E2EConfig,
                                        inject_start : Float64,
                                        inject_times : Array(Float64),
                                        settle_times : Array(Float64),
                                        e2e_lats : Array(Float64),
                                        admission_duration_ms : Float64,
                                        total_exec_ms : Float64,
                                        admitted : Int64,
                                        settled : Int64,
                                        warmup_admitted : Int64,
                                        warmup_duration_ms : Float64) : Tuple(Array(WindowBucket), Hash(String, ::JSON::Any))
        return {[] of WindowBucket, {} of String => ::JSON::Any} unless config.mode == "sustained"

        windows, peak_backlog, final_backlog = bin_sustained_windows(config, inject_start, inject_times, settle_times)
        in_span_s = Math.max(admission_duration_ms / 1000.0, config.duration_seconds.to_f64)
        out_span_s = Math.max(total_exec_ms / 1000.0, config.duration_seconds.to_f64)
        obs_in = in_span_s > 0.0 ? round3(admitted.to_f64 / in_span_s) : nil
        obs_out = out_span_s > 0.0 ? round3(settled.to_f64 / out_span_s) : nil
        comp_ratio = admitted > 0 ? round3(settled.to_f64 / admitted.to_f64) : nil
        first_p95, second_p95, drift = compute_half_window_drift(e2e_lats)

        rates = {
          "configured_in_msg_per_sec" => ::JSON::Any.new(config.sustained_rate_msg_per_sec),
          "observed_in_msg_per_sec"   => opt_float_json(obs_in),
          "observed_out_msg_per_sec"  => opt_float_json(obs_out),
          "completion_ratio"          => opt_float_json(comp_ratio),
          "peak_window_backlog"       => ::JSON::Any.new(peak_backlog.to_i64),
          "final_window_backlog"      => ::JSON::Any.new(final_backlog.to_i64),
          "warmup_messages_drained"   => ::JSON::Any.new(warmup_admitted),
          "warmup_duration_ms"        => ::JSON::Any.new(round3(warmup_duration_ms)),
          "first_half_p95_ms"         => opt_float_json(first_p95),
          "second_half_p95_ms"        => opt_float_json(second_p95),
          "latency_drift_ratio"       => opt_float_json(drift),
        } of String => ::JSON::Any
        {windows, rates}
      end

      private def bin_sustained_windows(config : E2EConfig,
                                        inject_start : Float64,
                                        inject_times : Array(Float64),
                                        settle_times : Array(Float64)) : Tuple(Array(WindowBucket), Int32, Int32)
        inj_buckets = Hash(Int32, Int32).new(0)
        comp_buckets = Hash(Int32, Int32).new(0)
        max_sec = Math.max(config.duration_seconds.to_i32 - 1, 0)

        inject_times.each do |stamp|
          sec = Math.max(((stamp - inject_start) / 1000.0).floor.to_i32, 0)
          inj_buckets[sec] = inj_buckets[sec] + 1
          max_sec = sec if sec > max_sec
        end
        settle_times.each do |stamp|
          sec = Math.max(((stamp - inject_start) / 1000.0).floor.to_i32, 0)
          comp_buckets[sec] = comp_buckets[sec] + 1
          max_sec = sec if sec > max_sec
        end

        backlog = 0
        peak_backlog = 0
        windows = (0..max_sec).map do |sec|
          inj = inj_buckets[sec]? || 0
          comp = comp_buckets[sec]? || 0
          backlog = Math.max(backlog + inj - comp, 0)
          peak_backlog = backlog if backlog > peak_backlog
          WindowBucket.new(sec, inj, comp, backlog)
        end
        {windows, peak_backlog, backlog}
      end

      private def compute_half_window_drift(e2e_lats : Array(Float64)) : Tuple(Float64?, Float64?, Float64?)
        half = e2e_lats.size // 2
        return {nil, nil, nil} if half <= 0
        first_p95 = percentiles(e2e_lats[0...half]).p95
        second_p95 = percentiles(e2e_lats[half..]).p95
        drift = (first_p95 && second_p95 && first_p95 > 0.0) ? round3(second_p95 / first_p95) : nil
        {first_p95, second_p95, drift}
      end

      private def opt_float_json(val : Float64?) : ::JSON::Any
        val ? ::JSON::Any.new(val) : ::JSON::Any.new(nil)
      end

      private def reconcile_database(store : ::Sebas::Platform::Store::Store,
                                     config : E2EConfig,
                                     warmup_admitted : Int64,
                                     admitted_ids : Array(String),
                                     rejected_ids : Set(String),
                                     dispatched_batches : Set(String),
                                     settle_order : Hash(String, Array(Int64)),
                                     provider_calls : Int64,
                                     provider_error_turns : Int64,
                                     observed_peak_concurrency : Int32,
                                     dup_sent : Int32,
                                     dup_matched : Int32,
                                     failures : Array(E2EFailure),
                                     failures_before : Int32) : E2EReconciliation
        db = store.db
        inputs_total = db.query_one("SELECT COUNT(*) FROM session_inputs", as: Int64)
        inputs_done = db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'done'", as: Int64)
        inputs_failed = db.query_one("SELECT COUNT(*) FROM session_inputs WHERE status = 'failed'", as: Int64)
        batches_total = db.query_one("SELECT COUNT(*) FROM session_batches", as: Int64)
        batches_done = db.query_one("SELECT COUNT(*) FROM session_batches WHERE status = 'done'", as: Int64)
        batches_failed = db.query_one("SELECT COUNT(*) FROM session_batches WHERE status = 'failed'", as: Int64)
        batches_running = db.query_one("SELECT COUNT(*) FROM session_batches WHERE status = 'running'", as: Int64)
        batches_pending = db.query_one(
          "SELECT COUNT(*) FROM session_batches WHERE status IN ('collecting', 'sealed', 'queued')", as: Int64
        )
        batches_clocks = db.query_one(
          "SELECT COUNT(*) FROM session_batches WHERE status IN ('done', 'failed') AND dispatched_at IS NOT NULL AND settled_at IS NOT NULL",
          as: Int64
        )
        members_total = db.query_one("SELECT COUNT(*) FROM session_batch_members", as: Int64)
        transcripts_total = db.query_one("SELECT COUNT(*) FROM transcripts", as: Int64)
        orphan_empty = db.query_one(
          "SELECT COUNT(*) FROM session_batches b WHERE NOT EXISTS " \
          "(SELECT 1 FROM session_batch_members m WHERE m.batch_id = b.batch_id)", as: Int64
        )
        cross_session = db.query_one(
          "SELECT COUNT(*) FROM session_batch_members m " \
          "JOIN session_inputs i ON i.event_id = m.event_id " \
          "JOIN session_batches b ON b.batch_id = m.batch_id " \
          "WHERE i.session_key != b.session_key", as: Int64
        )
        rejected_exec = count_rejected_executed(db, rejected_ids, dispatched_batches)
        ordering_violations = count_ordering_violations(settle_order)
        crosstalk = count_crosstalk_transcripts(store, config)
        expected_total = warmup_admitted + admitted_ids.size.to_i64
        expected_failures = if every = config.failure_every
                              expected_total // every.to_i64
                            else
                              0_i64
                            end

        check_counts_invariants(
          config, admitted_ids.size.to_i64, rejected_ids.size.to_i64, expected_total,
          inputs_total, inputs_done, inputs_failed, members_total,
          batches_total, batches_done, batches_failed, batches_running, batches_pending,
          batches_clocks, failures
        )
        check_isolation_and_side_effects(
          expected_total, transcripts_total, provider_calls, provider_error_turns,
          inputs_failed, batches_failed,
          expected_failures, observed_peak_concurrency, config.pool_max_concurrency,
          orphan_empty, cross_session, ordering_violations, crosstalk,
          rejected_exec, dup_sent, dup_matched, failures
        )

        E2EReconciliation.new(
          warmup_admitted: warmup_admitted,
          db_inputs_total: inputs_total,
          db_inputs_done: inputs_done,
          db_inputs_failed: inputs_failed,
          db_batches_total: batches_total,
          db_batches_done: batches_done,
          db_batches_failed: batches_failed,
          db_batches_running: batches_running,
          db_batches_pending: batches_pending,
          db_batches_with_stage_clocks: batches_clocks,
          db_members_total: members_total,
          db_transcripts_total: transcripts_total,
          provider_calls_total: provider_calls,
          expected_controlled_failures: expected_failures,
          provider_error_turns: provider_error_turns,
          orphan_empty_batches: orphan_empty,
          cross_session_mismatches: cross_session,
          ordering_violations: ordering_violations,
          crosstalk_transcripts: crosstalk,
          rejected_executed_count: rejected_exec,
          duplicate_probes_sent: dup_sent,
          duplicate_probes_matched: dup_matched,
          passed: failures.size == failures_before
        )
      end

      private def check_counts_invariants(config : E2EConfig,
                                          admitted : Int64, rejected : Int64, expected_total : Int64,
                                          inputs_total : Int64, inputs_done : Int64, inputs_failed : Int64,
                                          members_total : Int64, batches_total : Int64,
                                          batches_done : Int64, batches_failed : Int64,
                                          batches_running : Int64, batches_pending : Int64,
                                          batches_clocks : Int64,
                                          failures : Array(E2EFailure)) : Nil
        planned_size = config.total_measured_messages.to_i64
        if admitted + rejected != planned_size
          failures << E2EFailure.new("accounting_mismatch", "reconcile",
            "admitted(#{admitted}) + rejected(#{rejected}) != planned(#{planned_size})")
        end
        if !config.expect_capacity_rejections && rejected > 0
          failures << E2EFailure.new("unexpected_rejection", "admission",
            "非容量压测场景出现意外拒绝：#{rejected} 条", rejected)
        end
        if inputs_total != expected_total
          failures << E2EFailure.new("input_count_mismatch", "reconcile",
            "session_inputs 行数(#{inputs_total}) != expected(#{expected_total})")
        end
        if members_total != expected_total
          failures << E2EFailure.new("member_count_mismatch", "reconcile",
            "session_batch_members 行数(#{members_total}) != expected(#{expected_total})")
        end
        if inputs_done + inputs_failed != inputs_total
          failures << E2EFailure.new("unfinished_inputs", "reconcile",
            "存在未终态输入：done=#{inputs_done} failed=#{inputs_failed} / total=#{inputs_total}")
        end
        check_batch_states(batches_total, batches_done, batches_failed, batches_running,
          batches_pending, batches_clocks, expected_total, failures)
      end

      private def check_batch_states(batches_total : Int64, batches_done : Int64, batches_failed : Int64,
                                     batches_running : Int64, batches_pending : Int64,
                                     batches_clocks : Int64, expected_total : Int64,
                                     failures : Array(E2EFailure)) : Nil
        if batches_running > 0
          failures << E2EFailure.new("lingering_running_batches", "reconcile",
            "存在遗留 running 批次：#{batches_running}", batches_running)
        end
        if batches_pending > 0
          failures << E2EFailure.new("undrained_pending_batches", "reconcile",
            "存在未排空批次：#{batches_pending}", batches_pending)
        end
        if batches_total != expected_total || batches_done + batches_failed != batches_total
          failures << E2EFailure.new("unsettled_batches", "reconcile",
            "批次未全部合法 settle：done=#{batches_done} failed=#{batches_failed} total=#{batches_total} expected=#{expected_total}")
        end
        if batches_clocks != batches_total
          failures << E2EFailure.new("missing_stage_wall_clocks", "reconcile",
            "终态批次缺少 dispatched_at/settled_at：#{batches_clocks}/#{batches_total}")
        end
      end

      private def check_isolation_and_side_effects(expected_total : Int64,
                                                   transcripts_total : Int64,
                                                   provider_calls : Int64,
                                                   provider_error_turns : Int64,
                                                   inputs_failed : Int64,
                                                   batches_failed : Int64,
                                                   expected_failures : Int64,
                                                   observed_peak : Int32,
                                                   concurrency_limit : Int32,
                                                   orphan_empty : Int64,
                                                   cross_session : Int64,
                                                   ordering_violations : Int64,
                                                   crosstalk : Int64,
                                                   rejected_exec : Int64,
                                                   dup_sent : Int32,
                                                   dup_matched : Int32,
                                                   failures : Array(E2EFailure)) : Nil
        if observed_peak > concurrency_limit
          failures << E2EFailure.new("pool_concurrency_exceeded", "pool",
            "观测并发峰值(#{observed_peak}) 超过 Pool max_concurrency(#{concurrency_limit})")
        end
        if transcripts_total != expected_total * 2_i64
          failures << E2EFailure.new("transcript_side_effect_mismatch", "reconcile",
            "transcript 副作用条数(#{transcripts_total}) != 预期(#{expected_total * 2_i64})")
        end
        if provider_calls != expected_total
          failures << E2EFailure.new("provider_call_count_mismatch", "reconcile",
            "provider 调用数(#{provider_calls}) != 预期批次数(#{expected_total})")
        end
        if provider_error_turns != expected_failures || inputs_failed != expected_failures || batches_failed != expected_failures
          failures << E2EFailure.new("controlled_failure_mismatch", "reconcile",
            "受控失败终态不一致：turns=#{provider_error_turns} inputs_failed=#{inputs_failed} batches_failed=#{batches_failed} expected=#{expected_failures}")
        end
        check_integrity_zeroes(orphan_empty, cross_session, ordering_violations, crosstalk,
          rejected_exec, dup_sent, dup_matched, failures)
      end

      private def check_integrity_zeroes(orphan_empty : Int64, cross_session : Int64,
                                         ordering_violations : Int64, crosstalk : Int64,
                                         rejected_exec : Int64, dup_sent : Int32, dup_matched : Int32,
                                         failures : Array(E2EFailure)) : Nil
        if orphan_empty > 0
          failures << E2EFailure.new("orphan_empty_batches", "reconcile",
            "发现孤儿空批：#{orphan_empty}", orphan_empty)
        end
        if cross_session > 0
          failures << E2EFailure.new("cross_session_crosstalk", "reconcile",
            "发现跨会话串扰成员：#{cross_session}", cross_session)
        end
        if ordering_violations > 0
          failures << E2EFailure.new("session_ordering_violation", "reconcile",
            "同会话 settle 顺序违反保序：#{ordering_violations}", ordering_violations)
        end
        if crosstalk > 0
          failures << E2EFailure.new("crosstalk_transcript", "reconcile",
            "transcript 发现跨会话标记：#{crosstalk}", crosstalk)
        end
        if rejected_exec > 0
          failures << E2EFailure.new("rejected_event_executed", "reconcile",
            "被拒绝事件仍被落库或派发执行：#{rejected_exec}", rejected_exec)
        end
        if dup_sent > 0 && dup_matched != dup_sent
          failures << E2EFailure.new("duplicate_not_deduped", "admission",
            "同 event_id 重投未全部返回 duplicate：#{dup_matched}/#{dup_sent}")
        end
      end

      private def count_rejected_executed(db : ::DB::Database,
                                          rejected_ids : Set(String),
                                          dispatched_batches : Set(String)) : Int64
        count = 0_i64
        rejected_ids.each do |event_id|
          persisted = db.query_one("SELECT COUNT(*) FROM session_inputs WHERE event_id = ?", event_id, as: Int64)
          batch_id = db.query_one?("SELECT batch_id FROM session_batch_members WHERE event_id = ?", event_id, as: String)
          if persisted > 0 || (batch_id && dispatched_batches.includes?(batch_id))
            count += 1_i64
          end
        end
        count
      end

      private def count_ordering_violations(settle_order : Hash(String, Array(Int64))) : Int64
        settle_order.sum do |_session_key, seqs|
          sorted = seqs.dup.sort!
          seqs.each_with_index.count { |seq, idx| seq != sorted[idx] }.to_i64
        end
      end

      private def count_crosstalk_transcripts(store : ::Sebas::Platform::Store::Store,
                                              config : E2EConfig) : Int64
        count = 0_i64
        config.active_sessions.times do |session_idx|
          key = session_key_for(session_idx)
          store.transcripts(key).each do |row|
            row.content.scan(/sess(\d+):evt/).each do |match|
              count += 1_i64 if match[1].to_i32? != session_idx
            end
          end
        end
        count
      end

      # ---- 样本与资源工具 ----

      private def build_event_samples(config : E2EConfig,
                                      receipts : Array(Tuple(PlannedE2EInjection, ::Sebas::Sessions::Scheduling::AdmissionReceipt, Float64)),
                                      samples_by_batch : Hash(String, ::Sebas::Sessions::Scheduling::StageSample),
                                      timings : Hash(String, TurnTiming)) : Array(E2EEventSample)
        receipts.map do |item, receipt, admit_lat|
          stage = receipt.batch_id.empty? ? nil : samples_by_batch[receipt.batch_id]?
          timing = receipt.batch_id.empty? ? nil : timings[receipt.batch_id]?
          disp = stage.try(&.dispatched_monotonic_ms)
          pool_wait = (disp && timing) ? round3(pos_diff(disp, timing.started_ms)) : nil
          turn_exec = timing ? round3(pos_diff(timing.started_ms, timing.finished_ms)) : nil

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
            scheduled_offset_ms: round3(item.scheduled_offset_ms),
            admitted_monotonic_ms: stage.try(&.admitted_monotonic_ms).try { |val| round3(val) },
            dispatched_monotonic_ms: disp.try { |val| round3(val) },
            settled_monotonic_ms: stage.try(&.settled_monotonic_ms).try { |val| round3(val) },
            admission_latency_ms: round3(admit_lat),
            pool_wait_ms: pool_wait,
            turn_exec_ms: turn_exec,
            end_to_end_ms: stage.try(&.end_to_end_ms).try { |val| round3(val) }
          )
        end
      end

      private def percentiles(values : Array(Float64)) : E2ELatencyPercentiles
        return E2ELatencyPercentiles.new(nil, nil, nil, nil) if values.empty?
        sorted = values.sort
        E2ELatencyPercentiles.new(
          p50: round3(nearest_rank(sorted, 0.50)),
          p95: round3(nearest_rank(sorted, 0.95)),
          p99: round3(nearest_rank(sorted, 0.99)),
          max: round3(sorted.last)
        )
      end

      private def nearest_rank(sorted : Array(Float64), quantile : Float64) : Float64
        idx = (quantile * sorted.size).ceil.to_i - 1
        idx = 0 if idx < 0
        idx = sorted.size - 1 if idx >= sorted.size
        sorted[idx]
      end

      private def sample_rss(enabled : Bool) : Tuple(Float64?, String?)
        return {nil, "rss sampling disabled by config"} unless enabled
        status_path = "/proc/self/status"
        return {nil, "rss sampling unavailable on this platform (no /proc/self/status)"} unless File.exists?(status_path)
        File.each_line(status_path) do |line|
          if line.starts_with?("VmRSS:")
            kb = line.split[1]?.try(&.to_i64?)
            return {kb ? (kb.to_f64 / 1024.0) : nil, kb ? nil : "VmRSS parse failed"}
          end
        end
        {nil, "VmRSS not found in /proc/self/status"}
      rescue ex
        {nil, "rss sampling failed: #{ex.message}"}
      end

      private def sample_sqlite_sizes(db_path : Path?) : Tuple(Int64, Int64)
        return {0_i64, 0_i64} if db_path.nil?
        db_size = File.exists?(db_path) ? File.size(db_path) : 0_i64
        wal_path = Path["#{db_path}-wal"]
        wal_size = File.exists?(wal_path) ? File.size(wal_path) : 0_i64
        {db_size, wal_size}
      end

      private def pos_diff(start_ms : Float64, end_ms : Float64) : Float64
        diff = end_ms - start_ms
        diff >= 0.0 ? diff : 0.0
      end

      private def round3(val : Float64) : Float64
        (val * 1000.0).round / 1000.0
      end
    end
  end
end
