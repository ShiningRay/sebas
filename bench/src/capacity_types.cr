require "json"
require "../../src/agents/e2e_types"

# 多会话容量扫描基线数据契约类型（M6.6-WP6，#356；契约 runtime-benchmark.md §3.2、§4.3、§6）。
# 独立归属 bench/src/，不接入生产 src/main.cr。
# 严格区隔 sessions（会话数）、active_sessions（活跃会话数）、execution_concurrency（Pool 执行并发上限）
# 与 per_session_rate_msg_per_sec（单会话到达率），绝不将 100 会话混称为「100 并发」。
module Sebas
  module Bench
    module Capacity
      DEFAULT_TIERS = [1, 10, 50, 100]

      record CapacitySweepConfig,
        run_id : String,
        scenario_id : String = "capacity-sweep-v1",
        seed : Int64 = 42_i64,
        tier_sessions : Array(Int32) = DEFAULT_TIERS.dup,
        per_session_rate_msg_per_sec : Float64 = 1.0,
        duration_seconds : Int64 = 4_i64,
        warmup_seconds : Int64 = 1_i64,
        execution_concurrency : Int32 = 4,
        pool_session_queue_capacity : Int32 = 16,
        max_pending_batches : Int64 = 64_i64,
        max_pending_bytes : Int64 = 1_048_576_i64,
        message_bytes : Int32 = 256,
        distribution : String = "steady_rate", # steady_rate | hot_session
        provider_delay_ms : Int64 = 0_i64,
        expect_capacity_rejections : Bool = false,
        rounds_per_tier : Int32 = 2,
        anomaly_p95_ratio : Float64 = 2.0,
        anomaly_lag_ms_threshold : Float64 = 250.0,
        max_anomaly_reruns : Int32 = 1,
        drain_timeout_ms : Int64 = 60_000_i64,
        rss_sampling : Bool = true do
        def validate! : Nil
          unless Sebas::Agents::E2EConfig.safe_run_id?(run_id)
            raise ArgumentError.new("run_id 非法（仅允许 [A-Za-z0-9][A-Za-z0-9._-]{0,127} 且禁含 .. 或路径分隔符）")
          end
          raise ArgumentError.new("scenario_id 不能为空") if scenario_id.strip.empty?
          raise ArgumentError.new("tier_sessions 不能为空") if tier_sessions.empty?
          if tier_sessions.any? { |cnt| cnt <= 0 }
            raise ArgumentError.new("tier_sessions 全部元素必须为正整数")
          end
          if tier_sessions.uniq.size != tier_sessions.size
            raise ArgumentError.new("tier_sessions 不得包含重复档位")
          end
          validate_rates_and_limits!
        end

        private def validate_rates_and_limits! : Nil
          raise ArgumentError.new("per_session_rate_msg_per_sec 必须为正") unless per_session_rate_msg_per_sec > 0.0
          raise ArgumentError.new("duration_seconds 必须为正整数") unless duration_seconds > 0
          raise ArgumentError.new("warmup_seconds 必须为非负整数") if warmup_seconds < 0
          raise ArgumentError.new("execution_concurrency 必须为正整数") unless execution_concurrency > 0
          raise ArgumentError.new("pool_session_queue_capacity 必须为正整数") unless pool_session_queue_capacity > 0
          validate_queue_and_rounds!
        end

        private def validate_queue_and_rounds! : Nil
          raise ArgumentError.new("max_pending_batches 必须为正整数") unless max_pending_batches > 0
          raise ArgumentError.new("max_pending_bytes 必须为正整数") unless max_pending_bytes > 0
          raise ArgumentError.new("message_bytes 必须为非负整数") if message_bytes < 0
          raise ArgumentError.new("provider_delay_ms 必须为非负整数") if provider_delay_ms < 0
          raise ArgumentError.new("rounds_per_tier 必须为正整数") unless rounds_per_tier > 0
          raise ArgumentError.new("max_anomaly_reruns 必须为非负整数") if max_anomaly_reruns < 0
          unless {"steady_rate", "hot_session"}.includes?(distribution)
            raise ArgumentError.new("不支持的 distribution=#{distribution}（仅支持 steady_rate / hot_session）")
          end
        end
      end

      # 单档单轮实测记录（全部轮次含异常重跑均保留披露，绝不挑选最佳值）
      record TierAttempt,
        attempt_index : Int32,
        is_anomaly_rerun : Bool,
        rerun_reason : String?,
        run_id : String,
        sessions : Int32,
        active_sessions : Int32,
        execution_concurrency : Int32,
        per_session_rate_msg_per_sec : Float64,
        configured_total_rate_msg_per_sec : Float64,
        observed_in_msg_per_sec : Float64?,
        observed_out_msg_per_sec : Float64?,
        admitted : Int64,
        completed : Int64,
        rejected : Int64,
        rejection_rate : Float64,
        per_session_max_rejection_rate : Float64,
        deepest_queue_depth : Int32,
        final_pending_batches : Int64,
        oldest_wait_ms : Float64?,
        drain_time_ms : Float64,
        max_schedule_lag_ms : Float64,
        observed_max_concurrency : Int32,
        latency_ms : Sebas::Agents::E2ELatencyPercentiles,
        pool_wait_ms : Sebas::Agents::E2ELatencyPercentiles,
        hotspot_other_sessions_p95_ms : Float64?,
        resources : Sebas::Agents::ResourceSamples,
        correctness_passed : Bool,
        rejected_executed_count : Int64,
        crosstalk_transcripts : Int64,
        ordering_violations : Int64,
        failures : Array(Sebas::Agents::E2EFailure) do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "attempt_index", attempt_index
            json.field "is_anomaly_rerun", is_anomaly_rerun
            json.field "rerun_reason", rerun_reason
            json.field "run_id", run_id
            json.field "sessions", sessions
            json.field "active_sessions", active_sessions
            json.field "execution_concurrency", execution_concurrency
            json.field "per_session_rate_msg_per_sec", per_session_rate_msg_per_sec
            json.field "configured_total_rate_msg_per_sec", configured_total_rate_msg_per_sec
            json.field "observed_in_msg_per_sec", observed_in_msg_per_sec
            json.field "observed_out_msg_per_sec", observed_out_msg_per_sec
            json.field "admitted", admitted
            json.field "completed", completed
            json.field "rejected", rejected
            json.field "rejection_rate", rejection_rate
            json.field "per_session_max_rejection_rate", per_session_max_rejection_rate
            json.field "deepest_queue_depth", deepest_queue_depth
            json.field "final_pending_batches", final_pending_batches
            json.field "oldest_wait_ms", oldest_wait_ms
            json.field "drain_time_ms", drain_time_ms
            json.field "max_schedule_lag_ms", max_schedule_lag_ms
            json.field "observed_max_concurrency", observed_max_concurrency
            json.field "latency_ms", latency_ms
            json.field "pool_wait_ms", pool_wait_ms
            json.field "hotspot_other_sessions_p95_ms", hotspot_other_sessions_p95_ms
            json.field "resources", resources
            json.field "correctness_passed", correctness_passed
            json.field "rejected_executed_count", rejected_executed_count
            json.field "crosstalk_transcripts", crosstalk_transcripts
            json.field "ordering_violations", ordering_violations
            json.field "failures", failures
          end
        end
      end

      # 单档汇总（披露中位数、最小/最大离散范围及全部轮次；任一轮正确性失败则整档判失败）
      record TierSummary,
        sessions : Int32,
        active_sessions : Int32,
        execution_concurrency : Int32,
        per_session_rate_msg_per_sec : Float64,
        configured_total_rate_msg_per_sec : Float64,
        median_out_msg_per_sec : Float64?,
        median_p95_ms : Float64?,
        min_p95_ms : Float64?,
        max_p95_ms : Float64?,
        median_pool_wait_p95_ms : Float64?,
        median_drain_time_ms : Float64,
        max_rejection_rate : Float64,
        max_final_pending_batches : Int64,
        anomaly_detected : Bool,
        anomaly_reasons : Array(String),
        tier_correctness_passed : Bool,
        attempts : Array(TierAttempt) do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "sessions", sessions
            json.field "active_sessions", active_sessions
            json.field "execution_concurrency", execution_concurrency
            json.field "per_session_rate_msg_per_sec", per_session_rate_msg_per_sec
            json.field "configured_total_rate_msg_per_sec", configured_total_rate_msg_per_sec
            json.field "median_out_msg_per_sec", median_out_msg_per_sec
            json.field "median_p95_ms", median_p95_ms
            json.field "min_p95_ms", min_p95_ms
            json.field "max_p95_ms", max_p95_ms
            json.field "median_pool_wait_p95_ms", median_pool_wait_p95_ms
            json.field "median_drain_time_ms", median_drain_time_ms
            json.field "max_rejection_rate", max_rejection_rate
            json.field "max_final_pending_batches", max_final_pending_batches
            json.field "anomaly_detected", anomaly_detected
            json.field "anomaly_reasons", anomaly_reasons
            json.field "tier_correctness_passed", tier_correctness_passed
            json.field "attempts", attempts
          end
        end
      end

      # 完整容量扫描产出（含所有档位、扩展拐点分析与对齐 result-v1 的 summary 块）
      record CapacitySweepResult,
        run_id : String,
        scenario_id : String,
        measured : Bool,
        correctness_passed : Bool,
        provider_delay_ms : Int64,
        zero_delay_control : Bool,
        execution_concurrency : Int32,
        per_session_rate_msg_per_sec : Float64,
        distribution : String,
        tiers : Array(TierSummary),
        inflection_note : String,
        total_admitted : Int64,
        total_completed : Int64,
        total_rejected : Int64,
        max_drain_time_ms : Float64,
        highest_tier_out_msg_per_sec : Float64?,
        highest_tier_latency_ms : Sebas::Agents::E2ELatencyPercentiles,
        measurement : Hash(String, ::JSON::Any),
        failures : Array(Sebas::Agents::E2EFailure),
        event_samples_jsonl : String do
        # 对齐 bench/schema/result-v1.schema.json 的 summary 块
        def summary_hash : Hash(String, ::JSON::Any)
          {
            "measured"               => ::JSON::Any.new(measured),
            "correctness_passed"     => ::JSON::Any.new(correctness_passed),
            "admitted"               => ::JSON::Any.new(total_admitted),
            "completed"              => ::JSON::Any.new(total_completed),
            "rejected"               => ::JSON::Any.new(total_rejected),
            "errors"                 => ::JSON::Any.new(failures.size.to_i64),
            "drain_time_ms"          => ::JSON::Any.new(max_drain_time_ms),
            "throughput_msg_per_sec" => highest_tier_out_msg_per_sec ? ::JSON::Any.new(highest_tier_out_msg_per_sec.as(Float64)) : ::JSON::Any.new(nil),
            "latency_ms"             => ::JSON.parse(highest_tier_latency_ms.to_json),
          }
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "sweep_profile" do
              json.object do
                json.field "tier_sessions", tiers.map(&.sessions)
                json.field "execution_concurrency", execution_concurrency
                json.field "per_session_rate_msg_per_sec", per_session_rate_msg_per_sec
                json.field "distribution", distribution
                json.field "provider_delay_ms", provider_delay_ms
                json.field "zero_delay_control", zero_delay_control
                json.field "inflection_note", inflection_note
              end
            end
            json.field "measurement", measurement
            json.field "summary", summary_hash
            json.field "failures", failures
            json.field "tiers", tiers
          end
        end
      end
    end
  end
end
