require "json"
require "../platform/store/store"
require "./pool"
require "./e2e_types"

# 端到端基线对账、分位统计与资源采样模块（M6.6-WP4，#354）。
# 拆分自 e2e_harness.cr，承载确定性 SQLite 对账、全表 transcript 串扰扫描、
# sustained 秒级窗口稳定性统计、分位计算与 RSS/SQLite 尺寸采样。
module Sebas
  module Agents
    module E2EReconciler
      extend self

      def session_key_for(session_idx : Int32) : String
        Agents.session_key("bench", "acc0", "local", "sess-#{session_idx}")
      end

      def reconcile_database(store : ::Sebas::Platform::Store::Store,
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

      def build_sustained_stats(config : E2EConfig,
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

      def percentiles(values : Array(Float64)) : E2ELatencyPercentiles
        return E2ELatencyPercentiles.new(nil, nil, nil, nil) if values.empty?
        sorted = values.sort
        E2ELatencyPercentiles.new(
          p50: round3(nearest_rank(sorted, 0.50)),
          p95: round3(nearest_rank(sorted, 0.95)),
          p99: round3(nearest_rank(sorted, 0.99)),
          max: round3(sorted.last)
        )
      end

      def sample_rss(enabled : Bool) : Tuple(Float64?, String?)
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

      def sample_sqlite_sizes(db_path : Path?) : Tuple(Int64, Int64)
        return {0_i64, 0_i64} if db_path.nil?
        db_size = File.exists?(db_path) ? File.size(db_path) : 0_i64
        wal_path = Path["#{db_path}-wal"]
        wal_size = File.exists?(wal_path) ? File.size(wal_path) : 0_i64
        {db_size, wal_size}
      end

      def pos_diff(start_ms : Float64, end_ms : Float64) : Float64
        diff = end_ms - start_ms
        diff >= 0.0 ? diff : 0.0
      end

      def round3(val : Float64) : Float64
        (val * 1000.0).round / 1000.0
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
            "transcript 发现跨会话标记或非预期会话写入：#{crosstalk}", crosstalk)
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

      # 全表 DISTINCT session_key 串扰扫描（覆盖非活跃与未知会话键，消除只扫 0...active_sessions 的假阴性）
      private def count_crosstalk_transcripts(store : ::Sebas::Platform::Store::Store,
                                              config : E2EConfig) : Int64
        allowed = Hash(String, Int32).new
        config.active_sessions.times { |idx| allowed[session_key_for(idx)] = idx }

        count = 0_i64
        store.session_keys.each do |key|
          rows = store.transcripts(key)
          if expected_idx = allowed[key]?
            rows.each do |row|
              row.content.scan(/sess(\d+):evt/).each do |match|
                count += 1_i64 if match[1].to_i32? != expected_idx
              end
            end
          else
            count += rows.size.to_i64
          end
        end
        count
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

      private def nearest_rank(sorted : Array(Float64), quantile : Float64) : Float64
        idx = (quantile * sorted.size).ceil.to_i - 1
        idx = 0 if idx < 0
        idx = sorted.size - 1 if idx >= sorted.size
        sorted[idx]
      end
    end
  end
end
