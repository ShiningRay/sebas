require "json"
require "../../src/agents/e2e_harness"
require "./capacity_types"

# 多会话容量扫描执行器（M6.6-WP6，#356；契约 runtime-benchmark.md §3.2、§4.3、§6）。
#
# 核心约束：
# - 每个会话档位（1 / 10 / 50 / 100）与每轮尝试均使用完全隔离的独立 SQLite 数据库目录；
# - 固定每会话到达率（总到达率 = sessions × per_session_rate），Pool execution_concurrency 恒定，
#   绝不将 100 会话混称为「100 并发」；
# - 异常档触发有界重跑（max_anomaly_reruns）并保留全部尝试记录，绝不挑选最佳值隐藏抖动或失败；
# - 拒绝后仍执行、无限积压（final_pending_batches > 0）或跨会话串扰任一出现即判整次扫描失败。
module Sebas
  module Bench
    module Capacity
      class SweepHarness
        def initialize(@harness : Sebas::Agents::E2EHarness = Sebas::Agents::E2EHarness.new)
        end

        # 执行完整分档容量扫描；可选 extra_attempt_hook 供 spec 注入故障验证失败门槛或异常重跑
        def run(config : CapacitySweepConfig, work_root : Path,
                extra_attempt_hook : (Int32, Int32, Sebas::Platform::Store::Store, Sebas::Sessions::Scheduling::Registry -> Nil)? = nil) : CapacitySweepResult
          config.validate!
          Dir.mkdir_p(work_root)

          tier_summaries = [] of TierSummary
          all_failures = [] of Sebas::Agents::E2EFailure
          all_samples_io = IO::Memory.new
          total_sample_count = 0_i64
          all_measured = true
          sampler_failures = [] of ::JSON::Any

          config.tier_sessions.each do |session_count|
            summary, samples_jsonl, tier_sample_count, tier_measured, tier_sf = run_tier(
              config, work_root, session_count, extra_attempt_hook
            )
            tier_summaries << summary
            all_samples_io << samples_jsonl
            total_sample_count += tier_sample_count
            all_measured &&= tier_measured
            sampler_failures.concat(tier_sf)
            summary.attempts.each do |attempt|
              attempt.failures.each { |failure| all_failures << failure }
            end
          end

          build_sweep_result(
            config, tier_summaries, all_failures, all_samples_io.to_s,
            total_sample_count, all_measured, sampler_failures
          )
        end

        private def run_tier(config : CapacitySweepConfig,
                             work_root : Path,
                             session_count : Int32,
                             extra_attempt_hook : (Int32, Int32, Sebas::Platform::Store::Store, Sebas::Sessions::Scheduling::Registry -> Nil)?) : Tuple(TierSummary, String, Int64, Bool, Array(::JSON::Any))
          attempts = [] of TierAttempt
          samples_io = IO::Memory.new
          sample_count = 0_i64
          tier_measured = true
          tier_sf = [] of ::JSON::Any

          config.rounds_per_tier.times do |idx|
            attempt, jsonl, cnt, measured, sf = execute_single_attempt(
              config, work_root, session_count, idx + 1, false, nil, extra_attempt_hook
            )
            attempts << attempt
            samples_io << jsonl
            sample_count += cnt
            tier_measured &&= measured
            tier_sf.concat(sf)
          end

          anomaly_reasons = detect_tier_anomalies(config, attempts)
          if !anomaly_reasons.empty? && config.max_anomaly_reruns > 0
            config.max_anomaly_reruns.times do |rerun_idx|
              attempt_no = attempts.size + 1
              reason = anomaly_reasons.join("; ")
              attempt, jsonl, cnt, measured, sf = execute_single_attempt(
                config, work_root, session_count, attempt_no, true,
                "anomaly rerun ##{rerun_idx + 1}: #{reason}", extra_attempt_hook
              )
              attempts << attempt
              samples_io << jsonl
              sample_count += cnt
              tier_measured &&= measured
              tier_sf.concat(sf)
            end
          end

          summary = summarize_tier(config, session_count, attempts, anomaly_reasons)
          {summary, samples_io.to_s, sample_count, tier_measured, tier_sf}
        end

        private def execute_single_attempt(config : CapacitySweepConfig,
                                           work_root : Path,
                                           session_count : Int32,
                                           attempt_index : Int32,
                                           is_rerun : Bool,
                                           rerun_reason : String?,
                                           extra_attempt_hook : (Int32, Int32, Sebas::Platform::Store::Store, Sebas::Sessions::Scheduling::Registry -> Nil)?) : Tuple(TierAttempt, String, Int64, Bool, Array(::JSON::Any))
          total_rate = config.per_session_rate_msg_per_sec * session_count.to_f64
          attempt_run_id = "#{config.run_id}-s#{session_count}-a#{attempt_index}"
          attempt_dir = work_root / "tier-s#{session_count}-a#{attempt_index}"
          db_path = attempt_dir / "bench.db"

          e2e_cfg = Sebas::Agents::E2EConfig.new(
            run_id: attempt_run_id,
            scenario_id: config.scenario_id,
            mode: "sustained",
            seed: config.seed + session_count.to_i64 * 1000_i64 + attempt_index.to_i64,
            sessions: session_count,
            active_sessions: session_count,
            sustained_rate_msg_per_sec: total_rate,
            duration_seconds: config.duration_seconds,
            warmup_seconds: config.warmup_seconds,
            distribution: config.distribution,
            message_bytes: config.message_bytes,
            pool_max_concurrency: config.execution_concurrency,
            pool_session_queue_capacity: config.pool_session_queue_capacity,
            max_pending_batches: config.max_pending_batches,
            max_pending_bytes: config.max_pending_bytes,
            provider_delay_ms: config.provider_delay_ms,
            expect_capacity_rejections: config.expect_capacity_rejections,
            drain_timeout_ms: config.drain_timeout_ms,
            rss_sampling: config.rss_sampling
          )

          hook = if cb = extra_attempt_hook
                   ->(store : Sebas::Platform::Store::Store, reg : Sebas::Sessions::Scheduling::Registry) do
                     cb.call(session_count, attempt_index, store, reg)
                   end
                 end

          res = @harness.run(e2e_cfg, db_path, hook)
          attempt = to_tier_attempt(config, session_count, attempt_index, is_rerun, rerun_reason, total_rate, res)
          sf = res.measurement["sampler_failures"]?.try(&.as_a?) || [] of ::JSON::Any
          {attempt, res.events_jsonl, res.event_samples.size.to_i64, res.measured, sf}
        end

        private def to_tier_attempt(config : CapacitySweepConfig,
                                    session_count : Int32,
                                    attempt_index : Int32,
                                    is_rerun : Bool,
                                    rerun_reason : String?,
                                    total_rate : Float64,
                                    res : Sebas::Agents::E2EResult) : TierAttempt
          total_sent = res.admitted + res.rejected
          rej_rate = total_sent > 0 ? round4(res.rejected.to_f64 / total_sent.to_f64) : 0.0
          per_sess_max_rej = compute_per_session_max_rejection_rate(res)
          oldest_wait = compute_oldest_wait_ms(res.event_samples)
          hotspot_other_p95 = compute_hotspot_other_p95(config, res.event_samples)
          final_pending = res.reconciliation.db_batches_pending + res.reconciliation.db_batches_running

          obs_in = res.sustained_rates["observed_in_msg_per_sec"]?.try(&.as_f?)
          obs_out = res.sustained_rates["observed_out_msg_per_sec"]?.try(&.as_f?)

          TierAttempt.new(
            attempt_index: attempt_index,
            is_anomaly_rerun: is_rerun,
            rerun_reason: rerun_reason,
            run_id: res.run_id,
            sessions: session_count,
            active_sessions: session_count,
            execution_concurrency: config.execution_concurrency,
            per_session_rate_msg_per_sec: config.per_session_rate_msg_per_sec,
            configured_total_rate_msg_per_sec: round3(total_rate),
            observed_in_msg_per_sec: obs_in,
            observed_out_msg_per_sec: obs_out,
            admitted: res.admitted,
            completed: res.completed,
            rejected: res.rejected,
            rejection_rate: rej_rate,
            per_session_max_rejection_rate: per_sess_max_rej,
            deepest_queue_depth: res.pool.deepest_queue_depth,
            final_pending_batches: final_pending,
            oldest_wait_ms: oldest_wait,
            drain_time_ms: res.drain_time_ms,
            max_schedule_lag_ms: res.max_schedule_lag_ms,
            observed_max_concurrency: res.pool.observed_max_concurrency,
            latency_ms: res.latency_ms,
            pool_wait_ms: res.pool.pool_wait_ms,
            hotspot_other_sessions_p95_ms: hotspot_other_p95,
            resources: res.resources,
            correctness_passed: res.correctness_passed,
            rejected_executed_count: res.reconciliation.rejected_executed_count,
            crosstalk_transcripts: res.reconciliation.crosstalk_transcripts,
            ordering_violations: res.reconciliation.ordering_violations,
            failures: res.failures
          )
        end

        private def detect_tier_anomalies(config : CapacitySweepConfig,
                                          attempts : Array(TierAttempt)) : Array(String)
          reasons = [] of String
          if attempts.any? { |att| !att.correctness_passed }
            reasons << "correctness_failed"
          end
          p95s = attempts.compact_map(&.latency_ms.p95)
          if p95s.size >= 2
            min_p = p95s.min
            max_p = p95s.max
            if min_p > 1.0 && (max_p / min_p) >= config.anomaly_p95_ratio
              reasons << "p95_dispersion_ratio=#{round3(max_p / min_p)}>=#{config.anomaly_p95_ratio}"
            end
          end
          max_lag = attempts.max_of?(&.max_schedule_lag_ms) || 0.0
          if max_lag > config.anomaly_lag_ms_threshold
            reasons << "schedule_lag_ms=#{round3(max_lag)}>#{config.anomaly_lag_ms_threshold}"
          end
          reasons
        end

        private def summarize_tier(config : CapacitySweepConfig,
                                   session_count : Int32,
                                   attempts : Array(TierAttempt),
                                   anomaly_reasons : Array(String)) : TierSummary
          total_rate = round3(config.per_session_rate_msg_per_sec * session_count.to_f64)
          outs = attempts.compact_map(&.observed_out_msg_per_sec)
          p95s = attempts.compact_map(&.latency_ms.p95)
          pw95s = attempts.compact_map(&.pool_wait_ms.p95)
          drains = attempts.map(&.drain_time_ms)

          TierSummary.new(
            sessions: session_count,
            active_sessions: session_count,
            execution_concurrency: config.execution_concurrency,
            per_session_rate_msg_per_sec: config.per_session_rate_msg_per_sec,
            configured_total_rate_msg_per_sec: total_rate,
            median_out_msg_per_sec: median(outs),
            median_p95_ms: median(p95s),
            min_p95_ms: p95s.min?,
            max_p95_ms: p95s.max?,
            median_pool_wait_p95_ms: median(pw95s),
            median_drain_time_ms: median(drains) || 0.0,
            max_rejection_rate: attempts.max_of?(&.rejection_rate) || 0.0,
            max_final_pending_batches: attempts.max_of?(&.final_pending_batches) || 0_i64,
            anomaly_detected: !anomaly_reasons.empty?,
            anomaly_reasons: anomaly_reasons,
            tier_correctness_passed: attempts.all?(&.correctness_passed),
            attempts: attempts
          )
        end

        private def build_sweep_result(config : CapacitySweepConfig,
                                       tiers : Array(TierSummary),
                                       all_failures : Array(Sebas::Agents::E2EFailure),
                                       samples_jsonl : String,
                                       sample_count : Int64,
                                       all_measured : Bool,
                                       sampler_failures : Array(::JSON::Any)) : CapacitySweepResult
          total_admitted = tiers.sum { |tier| tier.attempts.sum(&.admitted) }
          total_completed = tiers.sum { |tier| tier.attempts.sum(&.completed) }
          total_rejected = tiers.sum { |tier| tier.attempts.sum(&.rejected) }
          max_drain = tiers.max_of?(&.median_drain_time_ms) || 0.0

          highest = tiers.max_by(&.sessions)
          highest_lat = median_percentiles(highest.attempts.map(&.latency_ms))
          sweep_ok = tiers.all?(&.tier_correctness_passed) && all_failures.empty?

          domain = if all_measured && sampler_failures.empty?
                     Sebas::Sessions::Scheduling::CLOCK_DOMAIN_MONOTONIC
                   else
                     Sebas::Sessions::Scheduling::CLOCK_DOMAIN_UNMEASURED
                   end
          measurement = {
            "clock_domain"            => ::JSON::Any.new(domain),
            "cross_process_merged"    => ::JSON::Any.new(false),
            "sample_retention_policy" => ::JSON::Any.new("keep_last_5"),
            "raw_samples_in_git"      => ::JSON::Any.new(false),
            "event_sample_count"      => ::JSON::Any.new(sample_count),
            "sampler_failures"        => ::JSON::Any.new(sampler_failures),
          } of String => ::JSON::Any

          CapacitySweepResult.new(
            run_id: config.run_id,
            scenario_id: config.scenario_id,
            measured: all_measured && sampler_failures.empty?,
            correctness_passed: sweep_ok,
            provider_delay_ms: config.provider_delay_ms,
            zero_delay_control: config.provider_delay_ms.zero?,
            execution_concurrency: config.execution_concurrency,
            per_session_rate_msg_per_sec: config.per_session_rate_msg_per_sec,
            distribution: config.distribution,
            tiers: tiers,
            inflection_note: analyze_inflection(config, tiers),
            total_admitted: total_admitted,
            total_completed: total_completed,
            total_rejected: total_rejected,
            max_drain_time_ms: round3(max_drain),
            highest_tier_out_msg_per_sec: highest.median_out_msg_per_sec,
            highest_tier_latency_ms: highest_lat,
            measurement: measurement,
            failures: all_failures,
            event_samples_jsonl: samples_jsonl
          )
        end

        private def analyze_inflection(config : CapacitySweepConfig, tiers : Array(TierSummary)) : String
          return "single tier only; capacity inflection requires multi-tier sweep (§4.3)" if tiers.size < 2
          sorted = tiers.sort_by(&.sessions)
          base = sorted.first
          base_p95 = base.median_p95_ms
          knee = sorted.find do |tier|
            p95 = tier.median_p95_ms
            out_r = tier.median_out_msg_per_sec
            rate_lag = out_r && out_r < tier.configured_total_rate_msg_per_sec * 0.90
            lat_jump = base_p95 && p95 && p95 > Math.max(base_p95 * 3.0, base_p95 + 50.0)
            rate_lag || lat_jump || tier.max_rejection_rate > 0.0
          end
          if found = knee
            "inflection observed at #{found.sessions} sessions (total_rate=#{found.configured_total_rate_msg_per_sec} msg/s, execution_concurrency=#{config.execution_concurrency}, median_p95=#{found.median_p95_ms}ms, median_out=#{found.median_out_msg_per_sec} msg/s, max_rej_rate=#{found.max_rejection_rate})"
          else
            "no saturation knee observed across tiers #{sorted.map(&.sessions).join("/")} at execution_concurrency=#{config.execution_concurrency}"
          end
        end

        private def compute_per_session_max_rejection_rate(res : Sebas::Agents::E2EResult) : Float64
          per_sess_total = Hash(String, Int64).new(0_i64)
          per_sess_rej = Hash(String, Int64).new(0_i64)
          res.event_samples.each do |sample|
            per_sess_total[sample.session_key] = per_sess_total[sample.session_key] + 1_i64
            if sample.receipt_status == "rejected"
              per_sess_rej[sample.session_key] = per_sess_rej[sample.session_key] + 1_i64
            end
          end
          max_rate = 0.0
          per_sess_total.each do |key, total|
            next unless total > 0
            rate = per_sess_rej[key].to_f64 / total.to_f64
            max_rate = rate if rate > max_rate
          end
          round4(max_rate)
        end

        private def compute_oldest_wait_ms(samples : Array(Sebas::Agents::E2EEventSample)) : Float64?
          waits = samples.compact_map do |sample|
            adm = sample.admitted_monotonic_ms
            disp = sample.dispatched_monotonic_ms
            (adm && disp && disp >= adm) ? (disp - adm) : nil
          end
          waits.max?.try { |val| round3(val) }
        end

        private def compute_hotspot_other_p95(config : CapacitySweepConfig,
                                              samples : Array(Sebas::Agents::E2EEventSample)) : Float64?
          return unless config.distribution == "hot_session"
          hot_key = Sebas::Agents::E2EReconciler.session_key_for(0)
          other_lats = samples.compact_map do |sample|
            sample.session_key == hot_key ? nil : sample.end_to_end_ms
          end
          return if other_lats.empty?
          Sebas::Agents::E2EReconciler.percentiles(other_lats).p95
        end

        private def median_percentiles(list : Array(Sebas::Agents::E2ELatencyPercentiles)) : Sebas::Agents::E2ELatencyPercentiles
          Sebas::Agents::E2ELatencyPercentiles.new(
            p50: median(list.compact_map(&.p50)),
            p95: median(list.compact_map(&.p95)),
            p99: median(list.compact_map(&.p99)),
            max: median(list.compact_map(&.max))
          )
        end

        private def median(values : Array(Float64)) : Float64?
          return if values.empty?
          sorted = values.sort
          mid = sorted.size // 2
          med = sorted.size.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.0)
          round3(med)
        end

        private def round3(val : Float64) : Float64
          (val * 1000.0).round / 1000.0
        end

        private def round4(val : Float64) : Float64
          (val * 10_000.0).round / 10_000.0
        end
      end
    end
  end
end
