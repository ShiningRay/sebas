require "json"

# 崩溃恢复成本与正确性基线数据契约类型（M6.6-WP5，#355；契约 runtime-benchmark.md §2、§3.1、§6）。
# 独立归属 bench/src/，不接入生产 src/main.cr。
module Sebas
  module Bench
    module Recovery
      SAFE_RUN_ID_REGEX = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/

      def self.safe_run_id?(value : String) : Bool
        return false unless SAFE_RUN_ID_REGEX.matches?(value)
        !value.includes?("..")
      end

      # 崩溃恢复场景配置（崩溃点各桶数量全部显式可复现）
      record RecoveryConfig,
        run_id : String,
        scenario_id : String = "recovery-v1",
        tier : String = "medium", # small | medium | large | custom
        seed : Int64 = 42_i64,
        sessions : Int32 = 8,
        active_sessions : Int32 = 8,
        pool_max_concurrency : Int32 = 4,
        pool_session_queue_capacity : Int32 = 16,
        completed_history_batches : Int32 = 50,
        unfinished_queued_batches : Int32 = 40,
        unfinished_collecting_batches : Int32 = 8,
        running_not_started_batches : Int32 = 8,
        running_completed_lost_cb_batches : Int32 = 6,
        running_started_dispatched_batches : Int32 = 6,
        unfinished_tasks : Int32 = 20,
        message_bytes : Int32 = 256,
        provider_delay_ms : Int64 = 0_i64,
        crash_mode : String = "real_process_kill", # real_process_kill | simulated_reopen
        drain_timeout_ms : Int64 = 30_000_i64,
        rss_sampling : Bool = true do
        def validate! : Nil
          unless Sebas::Bench::Recovery.safe_run_id?(run_id)
            raise ArgumentError.new("run_id 非法（仅允许 [A-Za-z0-9][A-Za-z0-9._-]{0,127} 且禁含 .. 或路径分隔符）")
          end
          raise ArgumentError.new("scenario_id 不能为空") if scenario_id.strip.empty?
          raise ArgumentError.new("sessions 必须为正整数") unless sessions > 0
          raise ArgumentError.new("active_sessions 须在 1..sessions 范围内") unless active_sessions >= 1 && active_sessions <= sessions
          raise ArgumentError.new("pool_max_concurrency 必须为正整数") unless pool_max_concurrency > 0
          raise ArgumentError.new("pool_session_queue_capacity 必须为正整数") unless pool_session_queue_capacity > 0
          unless {"real_process_kill", "simulated_reopen"}.includes?(crash_mode)
            raise ArgumentError.new("crash_mode 仅支持 real_process_kill / simulated_reopen")
          end
          validate_counts!
        end

        def total_unfinished_batches : Int32
          unfinished_queued_batches +
            unfinished_collecting_batches +
            running_not_started_batches +
            running_completed_lost_cb_batches +
            running_started_dispatched_batches
        end

        def expected_redispatch_batches : Int32
          unfinished_queued_batches +
            unfinished_collecting_batches +
            running_not_started_batches
        end

        def total_batches : Int32
          completed_history_batches + total_unfinished_batches
        end

        private def validate_counts! : Nil
          counts = [
            completed_history_batches, unfinished_queued_batches,
            unfinished_collecting_batches, running_not_started_batches,
            running_completed_lost_cb_batches, running_started_dispatched_batches,
            unfinished_tasks,
          ]
          raise ArgumentError.new("各批次与任务数量必须为非负整数") if counts.any? { |val| val < 0 }
          raise ArgumentError.new("未完成批次总量必须 > 0") unless total_unfinished_batches > 0
          raise ArgumentError.new("message_bytes 必须为非负整数") if message_bytes < 0
          raise ArgumentError.new("provider_delay_ms 必须为非负整数") if provider_delay_ms < 0
          raise ArgumentError.new("drain_timeout_ms 必须为正整数") unless drain_timeout_ms > 0
        end
      end

      # 崩溃前基线清单（由 seed 阶段原子落盘至 manifest.json，供重启后恢复进程精确对账）
      record CrashManifest,
        run_id : String,
        seed : Int64,
        seed_duration_ms : Float64,
        completed_history_batches : Hash(String, String), # batch_id => pre-crash settled_at
        completed_history_events : Array(String),
        queued_batches : Array(String),
        queued_events : Array(String),
        collecting_batches : Array(String),
        collecting_events : Array(String),
        running_not_started_batches : Array(String),
        running_not_started_events : Array(String),
        running_lost_cb_batches : Array(String),
        running_lost_cb_events : Array(String),
        running_dispatched_done_batches : Array(String),
        running_dispatched_done_events : Array(String),
        running_dispatched_unknown_batches : Array(String),
        running_dispatched_unknown_events : Array(String),
        unfinished_task_ids : Array(String) do
        include JSON::Serializable
      end

      # 外部渠道投递台账行（跨进程持久化于 deliveries.jsonl，用于精确核验零重复外部副作用）
      record DeliveryEntry,
        event_id : String,
        phase : String, # pre_crash | post_recovery
        message_id : String do
        include JSON::Serializable
      end

      # 正确性失败项（对齐 bench/schema/result-v1.schema.json failures 元素）
      record RecoveryFailure, code : String, stage : String, message : String, count : Int64? = nil do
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

      # 分位延迟（单调非降，无实测则全 nil）
      record RecoveryPercentiles, p50 : Float64?, p95 : Float64?, p99 : Float64?, max : Float64? do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "p50", p50
            json.field "p95", p95
            json.field "p99", p99
            json.field "max", max
          end
        end
      end

      # 恢复各阶段耗时（均来自重启后单进程单调时钟，绝不跨进程相减）
      record RecoveryPhases,
        seed_duration_ms : Float64,
        crash_kill_duration_ms : Float64?,
        store_reopen_ms : Float64,
        task_recover_ms : Float64,
        stale_scan_ms : Float64,
        intent_replay_ms : Float64,
        dispatch_kick_ms : Float64,
        drain_time_ms : Float64,
        total_recovery_ms : Float64 do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "seed_duration_ms", seed_duration_ms
            json.field "crash_kill_duration_ms", crash_kill_duration_ms
            json.field "store_reopen_ms", store_reopen_ms
            json.field "task_recover_ms", task_recover_ms
            json.field "stale_scan_ms", stale_scan_ms
            json.field "intent_replay_ms", intent_replay_ms
            json.field "dispatch_kick_ms", dispatch_kick_ms
            json.field "drain_time_ms", drain_time_ms
            json.field "total_recovery_ms", total_recovery_ms
          end
        end
      end

      # 恢复期资源采样（RSS + SQLite 主库与 WAL 尺寸变化）
      record RecoveryResources,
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

      # 幂等契约对照台账：显式区分「契约允许的重派」与「不可接受的重复副作用」
      record SideEffectAudit,
        allowed_redispatches_expected : Int64,
        allowed_redispatches_executed : Int64,
        interrupted_tasks_expected : Int64,
        interrupted_tasks_resumed : Int64,
        memo_short_circuited_replays : Int64,
        fail_closed_unknown_sends : Int64,
        pre_crash_deliveries_total : Int64,
        post_recovery_deliveries_total : Int64,
        completed_history_replayed : Int64,
        lost_cb_replayed : Int64,
        forbidden_duplicate_deliveries : Int64,
        forbidden_unknown_send_deliveries : Int64 do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "allowed_redispatches_expected", allowed_redispatches_expected
            json.field "allowed_redispatches_executed", allowed_redispatches_executed
            json.field "interrupted_tasks_expected", interrupted_tasks_expected
            json.field "interrupted_tasks_resumed", interrupted_tasks_resumed
            json.field "memo_short_circuited_replays", memo_short_circuited_replays
            json.field "fail_closed_unknown_sends", fail_closed_unknown_sends
            json.field "pre_crash_deliveries_total", pre_crash_deliveries_total
            json.field "post_recovery_deliveries_total", post_recovery_deliveries_total
            json.field "completed_history_replayed", completed_history_replayed
            json.field "lost_cb_replayed", lost_cb_replayed
            json.field "forbidden_duplicate_deliveries", forbidden_duplicate_deliveries
            json.field "forbidden_unknown_send_deliveries", forbidden_unknown_send_deliveries
          end
        end
      end

      # 恢复对账全集（§6：零重复成员、零游离批次、零错误 settled_at、零重复外部副作用）
      record RecoveryReconciliation,
        stale_sealed : Int32,
        stale_requeued : Int32,
        stale_failed : Int32,
        stale_settled : Int32,
        requeue_clock_clear_violations : Int64,
        collecting_clock_violations : Int64,
        db_inputs_total : Int64,
        db_inputs_done : Int64,
        db_inputs_failed : Int64,
        db_batches_total : Int64,
        db_batches_done : Int64,
        db_batches_failed : Int64,
        db_batches_running : Int64,
        db_batches_pending : Int64,
        duplicate_member_rows : Int64,
        orphan_empty_batches : Int64,
        cross_session_mismatches : Int64,
        wrong_settled_at_batches : Int64,
        mutated_history_settled_at : Int64,
        tasks_done_total : Int64,
        tasks_lingering_unfinished : Int64,
        side_effects : SideEffectAudit,
        passed : Bool do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "stale_sealed", stale_sealed
            json.field "stale_requeued", stale_requeued
            json.field "stale_failed", stale_failed
            json.field "stale_settled", stale_settled
            json.field "requeue_clock_clear_violations", requeue_clock_clear_violations
            json.field "collecting_clock_violations", collecting_clock_violations
            json.field "db_inputs_total", db_inputs_total
            json.field "db_inputs_done", db_inputs_done
            json.field "db_inputs_failed", db_inputs_failed
            json.field "db_batches_total", db_batches_total
            json.field "db_batches_done", db_batches_done
            json.field "db_batches_failed", db_batches_failed
            json.field "db_batches_running", db_batches_running
            json.field "db_batches_pending", db_batches_pending
            json.field "duplicate_member_rows", duplicate_member_rows
            json.field "orphan_empty_batches", orphan_empty_batches
            json.field "cross_session_mismatches", cross_session_mismatches
            json.field "wrong_settled_at_batches", wrong_settled_at_batches
            json.field "mutated_history_settled_at", mutated_history_settled_at
            json.field "tasks_done_total", tasks_done_total
            json.field "tasks_lingering_unfinished", tasks_lingering_unfinished
            json.field "side_effects", side_effects
            json.field "passed", passed
          end
        end
      end

      # 单条恢复重派事件采样（供仓库外 events.jsonl 原子落盘）
      record RecoveryEventSample,
        run_id : String,
        scenario_id : String,
        event_id : String,
        session_key : String,
        batch_id : String,
        category : String, # queued | collecting | running_not_started
        outcome : String,
        dispatched_monotonic_ms : Float64?,
        settled_monotonic_ms : Float64?,
        recovery_exec_ms : Float64? do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "event_id", event_id
            json.field "session_key", session_key
            json.field "batch_id", batch_id
            json.field "category", category
            json.field "outcome", outcome
            json.field "dispatched_monotonic_ms", dispatched_monotonic_ms
            json.field "settled_monotonic_ms", settled_monotonic_ms
            json.field "recovery_exec_ms", recovery_exec_ms
          end
        end
      end

      # 崩溃恢复单次运行产出
      record RecoveryResult,
        run_id : String,
        scenario_id : String,
        tier : String,
        crash_mode : String,
        measured : Bool,
        correctness_passed : Bool,
        unfinished_batches_input : Int64,
        completed_history_input : Int64,
        unfinished_tasks_input : Int64,
        redispatched_completed : Int64,
        fail_closed_batches : Int64,
        throughput_msg_per_sec : Float64?,
        latency_ms : RecoveryPercentiles,
        phases : RecoveryPhases,
        resources : RecoveryResources,
        reconciliation : RecoveryReconciliation,
        measurement : Hash(String, ::JSON::Any),
        failures : Array(RecoveryFailure),
        event_samples : Array(RecoveryEventSample) do
        # 对齐 bench/schema/result-v1.schema.json 的 summary 块
        def summary_hash : Hash(String, ::JSON::Any)
          {
            "measured"               => ::JSON::Any.new(measured),
            "correctness_passed"     => ::JSON::Any.new(correctness_passed),
            "admitted"               => ::JSON::Any.new(unfinished_batches_input),
            "completed"              => ::JSON::Any.new(redispatched_completed + reconciliation.stale_settled.to_i64),
            "rejected"               => ::JSON::Any.new(0_i64),
            "errors"                 => ::JSON::Any.new(failures.size.to_i64),
            "drain_time_ms"          => ::JSON::Any.new(phases.total_recovery_ms),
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
            json.field "tier", tier
            json.field "crash_mode", crash_mode
            json.field "history_profile" do
              json.object do
                json.field "completed_history_batches", completed_history_input
                json.field "unfinished_batches", unfinished_batches_input
                json.field "unfinished_tasks", unfinished_tasks_input
                json.field "redispatched_completed", redispatched_completed
                json.field "fail_closed_batches", fail_closed_batches
              end
            end
            json.field "measurement", measurement
            json.field "summary", summary_hash
            json.field "failures", failures
            json.field "phases", phases
            json.field "resources", resources
            json.field "reconciliation", reconciliation
          end
        end
      end
    end
  end
end
