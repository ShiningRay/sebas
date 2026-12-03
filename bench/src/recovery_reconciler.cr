require "json"
require "../../src/platform/store/store"
require "./recovery_types"

# 崩溃恢复确定性对账与资源采样模块（M6.6-WP5，#355；契约 runtime-benchmark.md §3.1、§6）。
# 负责两阶段断言：
# 1. verify_post_stale_scan：在 Recovery.recover_stale 之后、recover_dispatch 之前立即核对
#    Running→Queued 清空 dispatched_at/settled_at、Collecting→Sealed→Queued 不写执行时刻；
# 2. reconcile_final：恢复收敛后全表核验零重复成员、零游离批、零错误 settled_at、已完成历史零重放、
#    跨进程外部副作用台账零违规重复。
module Sebas
  module Bench
    module Recovery
      module Reconciler
        extend self

        record PostScanAudit,
          requeue_clock_clear_violations : Int64,
          collecting_clock_violations : Int64

        def verify_post_stale_scan(store : ::Sebas::Platform::Store::Store,
                                   manifest : CrashManifest,
                                   failures : Array(RecoveryFailure)) : PostScanAudit
          requeue_viol = 0_i64
          manifest.running_not_started_batches.each do |batch_id|
            row = store.session_batch(batch_id)
            if row.nil? || row.status != "queued" || !row.dispatched_at.nil? || !row.settled_at.nil?
              requeue_viol += 1_i64
            end
          end

          collecting_viol = 0_i64
          manifest.collecting_batches.each do |batch_id|
            row = store.session_batch(batch_id)
            if row.nil? || row.status != "queued" || row.seal_reason != "recovery" ||
               !row.dispatched_at.nil? || !row.settled_at.nil?
              collecting_viol += 1_i64
            end
          end

          if requeue_viol > 0
            failures << RecoveryFailure.new("requeue_stage_clock_not_cleared", "recover_stale",
              "Running→Queued 回退未清空 dispatched_at/settled_at 或状态错误：#{requeue_viol}", requeue_viol)
          end
          if collecting_viol > 0
            failures << RecoveryFailure.new("collecting_recovery_clock_violation", "recover_stale",
              "Collecting→Sealed→Queued 恢复封存状态或阶段墙钟违规：#{collecting_viol}", collecting_viol)
          end

          PostScanAudit.new(requeue_viol, collecting_viol)
        end

        def reconcile_final(store : ::Sebas::Platform::Store::Store,
                            manifest : CrashManifest,
                            stale_summary : ::Sebas::Sessions::Scheduling::Recovery::Summary,
                            post_scan : PostScanAudit,
                            deliveries : Array(DeliveryEntry),
                            redispatched_executed : Int64,
                            interrupted_tasks_resumed : Int64,
                            memo_short_circuited : Int64,
                            fail_closed_unknown : Int64,
                            failures : Array(RecoveryFailure),
                            failures_before : Int32) : RecoveryReconciliation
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
          dup_members = db.query_one(
            "SELECT COUNT(*) FROM (SELECT event_id FROM session_batch_members GROUP BY event_id HAVING COUNT(*) > 1)",
            as: Int64
          )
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
          wrong_settled = count_wrong_settled_at(db)
          mutated_history = count_mutated_history_settled_at(store, manifest)
          tasks_done = db.query_one("SELECT COUNT(*) FROM tasks WHERE status = 'done'", as: Int64)
          tasks_unfinished = db.query_one("SELECT COUNT(*) FROM tasks WHERE status NOT IN ('done', 'failed')", as: Int64)

          side_effects = audit_side_effects(
            manifest, deliveries, redispatched_executed, interrupted_tasks_resumed,
            memo_short_circuited, fail_closed_unknown, failures
          )

          check_db_invariants(
            manifest, stale_summary, inputs_total, inputs_done, inputs_failed,
            batches_total, batches_done, batches_failed, batches_running, batches_pending,
            dup_members, orphan_empty, cross_session, wrong_settled, mutated_history,
            tasks_unfinished, failures
          )

          RecoveryReconciliation.new(
            stale_sealed: stale_summary.sealed,
            stale_requeued: stale_summary.requeued,
            stale_failed: stale_summary.failed,
            stale_settled: stale_summary.settled,
            requeue_clock_clear_violations: post_scan.requeue_clock_clear_violations,
            collecting_clock_violations: post_scan.collecting_clock_violations,
            db_inputs_total: inputs_total,
            db_inputs_done: inputs_done,
            db_inputs_failed: inputs_failed,
            db_batches_total: batches_total,
            db_batches_done: batches_done,
            db_batches_failed: batches_failed,
            db_batches_running: batches_running,
            db_batches_pending: batches_pending,
            duplicate_member_rows: dup_members,
            orphan_empty_batches: orphan_empty,
            cross_session_mismatches: cross_session,
            wrong_settled_at_batches: wrong_settled,
            mutated_history_settled_at: mutated_history,
            tasks_done_total: tasks_done,
            tasks_lingering_unfinished: tasks_unfinished,
            side_effects: side_effects,
            passed: failures.size == failures_before
          )
        end

        def percentiles(values : Array(Float64)) : RecoveryPercentiles
          return RecoveryPercentiles.new(nil, nil, nil, nil) if values.empty?
          sorted = values.sort
          RecoveryPercentiles.new(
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

        private def count_wrong_settled_at(db : ::DB::Database) : Int64
          # 1. 非终态批不得带 settled_at；2. 已派发终态批（done/failed）必须同时具备 dispatched_at 与 settled_at
          non_terminal_with_settled = db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE status IN ('collecting', 'sealed', 'queued', 'running') AND settled_at IS NOT NULL",
            as: Int64
          )
          terminal_missing_clocks = db.query_one(
            "SELECT COUNT(*) FROM session_batches WHERE status IN ('done', 'failed') AND (dispatched_at IS NULL OR settled_at IS NULL)",
            as: Int64
          )
          non_terminal_with_settled + terminal_missing_clocks
        end

        private def count_mutated_history_settled_at(store : ::Sebas::Platform::Store::Store,
                                                     manifest : CrashManifest) : Int64
          mutated = 0_i64
          manifest.completed_history_batches.each do |batch_id, original_settled_at|
            row = store.session_batch(batch_id)
            if row.nil? || row.status != "done" || row.settled_at != original_settled_at
              mutated += 1_i64
            end
          end
          mutated
        end

        private def audit_side_effects(manifest : CrashManifest,
                                       deliveries : Array(DeliveryEntry),
                                       redispatched_executed : Int64,
                                       interrupted_tasks_resumed : Int64,
                                       memo_short_circuited : Int64,
                                       fail_closed_unknown : Int64,
                                       failures : Array(RecoveryFailure)) : SideEffectAudit
          pre_counts = Hash(String, Int64).new(0_i64)
          post_counts = Hash(String, Int64).new(0_i64)
          total_counts = Hash(String, Int64).new(0_i64)
          deliveries.each do |entry|
            total_counts[entry.event_id] = total_counts[entry.event_id] + 1_i64
            if entry.phase == "pre_crash"
              pre_counts[entry.event_id] = pre_counts[entry.event_id] + 1_i64
            else
              post_counts[entry.event_id] = post_counts[entry.event_id] + 1_i64
            end
          end

          history_replayed = manifest.completed_history_events.sum { |eid| post_counts[eid] }
          lost_cb_replayed = manifest.running_lost_cb_events.sum { |eid| post_counts[eid] }
          dispatched_done_replayed = manifest.running_dispatched_done_events.sum { |eid| post_counts[eid] }
          unknown_delivered = manifest.running_dispatched_unknown_events.sum { |eid| total_counts[eid] }
          dup_events = total_counts.values.count { |cnt| cnt > 1_i64 }.to_i64
          dup_deliveries = Math.max(dup_events, dispatched_done_replayed)

          expected_redispatch = (manifest.queued_events.size +
                                 manifest.collecting_events.size +
                                 manifest.running_not_started_events.size).to_i64
          allowed_events = manifest.queued_events + manifest.collecting_events + manifest.running_not_started_events
          missing_allowed = allowed_events.count { |eid| post_counts[eid] != 1_i64 }.to_i64
          post_recovery_total = deliveries.count(&.phase.==("post_recovery")).to_i64

          record_side_effect_failures(
            history_replayed, lost_cb_replayed, dup_deliveries, unknown_delivered,
            missing_allowed, expected_redispatch, redispatched_executed, post_recovery_total,
            manifest.unfinished_task_ids.size.to_i64, interrupted_tasks_resumed,
            manifest.running_dispatched_done_events.size.to_i64, memo_short_circuited,
            manifest.running_dispatched_unknown_events.size.to_i64, fail_closed_unknown,
            failures
          )

          SideEffectAudit.new(
            allowed_redispatches_expected: expected_redispatch,
            allowed_redispatches_executed: redispatched_executed,
            interrupted_tasks_expected: manifest.unfinished_task_ids.size.to_i64,
            interrupted_tasks_resumed: interrupted_tasks_resumed,
            memo_short_circuited_replays: memo_short_circuited,
            fail_closed_unknown_sends: fail_closed_unknown,
            pre_crash_deliveries_total: deliveries.count(&.phase.==("pre_crash")).to_i64,
            post_recovery_deliveries_total: post_recovery_total,
            completed_history_replayed: history_replayed,
            lost_cb_replayed: lost_cb_replayed,
            forbidden_duplicate_deliveries: dup_deliveries,
            forbidden_unknown_send_deliveries: unknown_delivered
          )
        end

        private def record_side_effect_failures(history_replayed : Int64,
                                                lost_cb_replayed : Int64,
                                                dup_deliveries : Int64,
                                                unknown_delivered : Int64,
                                                missing_allowed : Int64,
                                                expected_redispatch : Int64,
                                                redispatched_executed : Int64,
                                                post_recovery_total : Int64,
                                                expected_tasks : Int64,
                                                resumed_tasks : Int64,
                                                expected_memo_short : Int64,
                                                memo_short_circuited : Int64,
                                                expected_fail_closed : Int64,
                                                fail_closed_unknown : Int64,
                                                failures : Array(RecoveryFailure)) : Nil
          if history_replayed > 0
            failures << RecoveryFailure.new("completed_history_replayed", "side_effect",
              "已完成历史副作用在恢复期被重放：#{history_replayed}", history_replayed)
          end
          if lost_cb_replayed > 0
            failures << RecoveryFailure.new("lost_cb_side_effect_replayed", "side_effect",
              "已完成回调丢失批次在恢复期被重复投递：#{lost_cb_replayed}", lost_cb_replayed)
          end
          if dup_deliveries > 0
            failures << RecoveryFailure.new("duplicate_external_side_effect", "side_effect",
              "检测到重复外部投递副作用：#{dup_deliveries}", dup_deliveries)
          end
          if unknown_delivered > 0
            failures << RecoveryFailure.new("unknown_send_not_fail_closed", "side_effect",
              "处于 intent 未知态的外部发送未 fail-closed 而被盲目重发：#{unknown_delivered}", unknown_delivered)
          end
          if missing_allowed > 0 || redispatched_executed != expected_redispatch || post_recovery_total != expected_redispatch
            failures << RecoveryFailure.new("allowed_redispatch_mismatch", "dispatch",
              "允许重派批次未恰一次执行：executed=#{redispatched_executed}/#{expected_redispatch}, post_deliveries=#{post_recovery_total}, missing=#{missing_allowed}")
          end
          if resumed_tasks != expected_tasks
            failures << RecoveryFailure.new("interrupted_tasks_mismatch", "task_recover",
              "中断任务未全部续跑收敛：resumed=#{resumed_tasks}/#{expected_tasks}")
          end
          if memo_short_circuited != expected_memo_short || fail_closed_unknown != expected_fail_closed
            failures << RecoveryFailure.new("intent_replay_audit_mismatch", "intent_replay",
              "intent 幂等重放分类不符：memo_short=#{memo_short_circuited}/#{expected_memo_short}, fail_closed=#{fail_closed_unknown}/#{expected_fail_closed}")
          end
        end

        private def check_db_invariants(manifest : CrashManifest,
                                        stale_summary : ::Sebas::Sessions::Scheduling::Recovery::Summary,
                                        inputs_total : Int64, inputs_done : Int64, inputs_failed : Int64,
                                        batches_total : Int64, batches_done : Int64, batches_failed : Int64,
                                        batches_running : Int64, batches_pending : Int64,
                                        dup_members : Int64, orphan_empty : Int64, cross_session : Int64,
                                        wrong_settled : Int64, mutated_history : Int64,
                                        tasks_unfinished : Int64,
                                        failures : Array(RecoveryFailure)) : Nil
          expected_batches = (manifest.completed_history_batches.size +
                              manifest.queued_batches.size +
                              manifest.collecting_batches.size +
                              manifest.running_not_started_batches.size +
                              manifest.running_lost_cb_batches.size +
                              manifest.running_dispatched_done_batches.size +
                              manifest.running_dispatched_unknown_batches.size).to_i64
          expected_failed = (manifest.running_dispatched_done_batches.size +
                             manifest.running_dispatched_unknown_batches.size).to_i64
          expected_done = expected_batches - expected_failed

          if batches_total != expected_batches || inputs_total != expected_batches
            failures << RecoveryFailure.new("batch_or_input_count_mismatch", "reconcile",
              "全表行数不符预期：batches=#{batches_total} inputs=#{inputs_total} expected=#{expected_batches}")
          end
          if batches_done != expected_done || batches_failed != expected_failed
            failures << RecoveryFailure.new("terminal_split_mismatch", "reconcile",
              "批次终态分布不符：done=#{batches_done}/#{expected_done} failed=#{batches_failed}/#{expected_failed}")
          end
          if inputs_done != expected_done || inputs_failed != expected_failed
            failures << RecoveryFailure.new("input_terminal_split_mismatch", "reconcile",
              "输入终态分布不符：done=#{inputs_done}/#{expected_done} failed=#{inputs_failed}/#{expected_failed}")
          end
          if stale_summary.sealed != manifest.collecting_batches.size ||
             stale_summary.requeued != manifest.running_not_started_batches.size ||
             stale_summary.settled != manifest.running_lost_cb_batches.size ||
             stale_summary.failed != expected_failed.to_i32
            failures << RecoveryFailure.new("stale_summary_mismatch", "recover_stale",
              "recover_stale 分类计数不符预期：sealed=#{stale_summary.sealed} requeued=#{stale_summary.requeued} settled=#{stale_summary.settled} failed=#{stale_summary.failed}")
          end
          check_zero_violations(batches_running, batches_pending, dup_members, orphan_empty,
            cross_session, wrong_settled, mutated_history, tasks_unfinished, failures)
        end

        private def check_zero_violations(batches_running : Int64, batches_pending : Int64,
                                          dup_members : Int64, orphan_empty : Int64,
                                          cross_session : Int64, wrong_settled : Int64,
                                          mutated_history : Int64, tasks_unfinished : Int64,
                                          failures : Array(RecoveryFailure)) : Nil
          if batches_running > 0 || batches_pending > 0
            failures << RecoveryFailure.new("lingering_unfinished_batches", "reconcile",
              "恢复后仍遗留未终态批次：running=#{batches_running} pending=#{batches_pending}")
          end
          if dup_members > 0
            failures << RecoveryFailure.new("duplicate_batch_members", "reconcile",
              "发现重复批次成员行：#{dup_members}", dup_members)
          end
          if orphan_empty > 0
            failures << RecoveryFailure.new("orphan_empty_batches", "reconcile",
              "发现游离空批：#{orphan_empty}", orphan_empty)
          end
          if cross_session > 0
            failures << RecoveryFailure.new("cross_session_crosstalk", "reconcile",
              "发现跨会话成员错配：#{cross_session}", cross_session)
          end
          if wrong_settled > 0
            failures << RecoveryFailure.new("wrong_settled_at", "reconcile",
              "发现错误或缺失的 settled_at/dispatched_at：#{wrong_settled}", wrong_settled)
          end
          if mutated_history > 0
            failures << RecoveryFailure.new("mutated_history_settled_at", "reconcile",
              "已完成历史批次的 settled_at 在恢复期被篡改：#{mutated_history}", mutated_history)
          end
          if tasks_unfinished > 0
            failures << RecoveryFailure.new("unfinished_tasks_remaining", "reconcile",
              "恢复后仍有未收敛任务：#{tasks_unfinished}", tasks_unfinished)
          end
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
end
