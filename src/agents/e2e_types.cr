require "json"

# 端到端突发与持续低频基线数据契约类型（M6.6-WP4，#354；契约 runtime-benchmark.md §4、§6）。
# 拆分自 e2e_harness.cr，承载配置校验、逐事件采样、分位、资源与对账值对象及 JSON 序列化。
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
      # 安全 run_id 白名单（对齐 bench/lib/sebas_bench/generator.rb#safe_run_id?，拦截路径穿越）
      SAFE_RUN_ID_REGEX = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/

      def self.safe_run_id?(value : String) : Bool
        return false unless SAFE_RUN_ID_REGEX.matches?(value)
        !value.includes?("..")
      end

      def validate! : Nil
        unless E2EConfig.safe_run_id?(run_id)
          raise ArgumentError.new("run_id 非法（仅允许 [A-Za-z0-9][A-Za-z0-9._-]{0,127} 且禁含 .. 或路径分隔符）")
        end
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
      throughput_msg_per_sec : Float64?, # settled（done + failed）总速率；受控失败场景单独标 failed 数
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
  end
end
