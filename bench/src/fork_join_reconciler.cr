require "json"
require "../../src/platform/store/store"
require "../../src/agents/pool"
require "../../src/agents/e2e_reconciler"
require "../../src/orchestration/fork/executor"
require "./fork_join_types"

# fork/join 确定性对账模块（M6.6-WP7，#357；契约 runtime-benchmark.md §6）。
# 拆分自 fork_join_harness.cr，负责：
# - 全表 store.session_keys 跨会话回写扫描（除父会话与 done 成员合法五段键外零额外会话）；
# - 成员任务树总量与归属核验、父会话 transcript 总行数与 join.report role="system" 核验；
# - L3 索引三元组严格无重复双射校验；
# - success / failure / partial / timeout 四路径成员终态分布精确断言。
module Sebas
  module Bench
    module ForkJoin
      module Reconciler
        extend self

        FIVE_SEGMENT_FORK_KEY = /\Aagent:[^:]+:internal:fork:fork:[0-9a-f]+:\d+\z/

        def reconcile_case(store : ::Sebas::Platform::Store::Store,
                           parent_task_id : String,
                           parent_session : String,
                           parent_transcript_lines : Int32,
                           fork_id : String,
                           member_count : Int32,
                           outcome_path : String,
                           round : Int32,
                           mode : String,
                           expected_outcome : String,
                           member_results : Array(::Sebas::Orchestration::Fork::Executor::MemberResult),
                           stage_totals : Hash(String, Float64),
                           join_write_ms : Float64,
                           memo_replay_ms : Float64,
                           e2e_total_ms : Float64,
                           memo_dup_ok : Bool,
                           recover_ok : Bool,
                           boundary : BoundaryAudit,
                           sqlite_delta : Int64,
                           failures : Array(Sebas::Agents::E2EFailure)) : ForkCaseAttempt
          tasks_ok, l2_ok, done_cnt, failed_cnt, expected_sessions, done_sessions = inspect_member_tasks(
            store, parent_task_id, fork_id, member_count
          )
          cross_violations, sessions_ok = check_sessions_and_crosstalk(
            store, parent_session, expected_sessions, done_sessions, member_results
          )
          l1_count, l1_role_ok, parent_lines_ok, report = inspect_parent_session(
            store, parent_session, parent_transcript_lines
          )
          observed_outcome = report.try(&.["outcome"]?.try(&.as_s?)) || "missing"
          l3_ok = verify_l3_report(store, report, fork_id, mode, member_count, expected_sessions)

          record_case_failures(
            tasks_ok, sessions_ok, cross_violations, l1_count, l1_role_ok, parent_lines_ok,
            l2_ok, l3_ok, outcome_path, expected_outcome, observed_outcome,
            done_cnt, failed_cnt, member_count, failures
          )

          stages = build_stages(stage_totals, join_write_ms, memo_replay_ms, e2e_total_ms)

          ForkCaseAttempt.new(
            member_count: member_count,
            outcome_path: outcome_path,
            round: round,
            fork_id: fork_id,
            mode: mode,
            expected_outcome: expected_outcome,
            observed_outcome: observed_outcome,
            done_members: done_cnt,
            failed_members: failed_cnt,
            stages: stages,
            member_tasks_complete: tasks_ok,
            member_sessions_valid: sessions_ok,
            cross_session_violations: cross_violations,
            l1_join_report_count: l1_count,
            l2_member_transcripts_valid: l2_ok,
            l3_index_triples_valid: l3_ok,
            memo_replay_duplicate_ok: memo_dup_ok,
            recover_idempotent_ok: recover_ok,
            boundary: boundary,
            sqlite_delta_bytes: sqlite_delta,
            correctness_passed: failures.empty?,
            failures: failures
          )
        end

        private def inspect_member_tasks(store : ::Sebas::Platform::Store::Store,
                                         parent_task_id : String,
                                         fork_id : String,
                                         member_count : Int32) : Tuple(Bool, Bool, Int32, Int32, Hash(String, String), Set(String))
          tasks_ok = true
          l2_ok = true
          done_cnt = 0
          failed_cnt = 0
          expected_sessions = Hash(String, String).new
          done_sessions = Set(String).new

          db_child_count = store.db.query_one(
            "SELECT COUNT(*) FROM tasks WHERE kind = 'fork_child' AND parent_id = ?",
            parent_task_id, as: Int64
          )
          tasks_ok = false unless db_child_count == member_count.to_i64

          (1..member_count).each do |idx|
            tid = "#{fork_id}:#{idx}"
            skey = ::Sebas::Agents.session_key("bench", "internal", "fork", "#{fork_id}:#{idx}")
            expected_sessions[tid] = skey
            status = store.task_status?(tid)
            if status.nil?
              tasks_ok = false
              next
            end
            task = store.task(tid)
            tasks_ok = false unless task.kind == "fork_child" && task.parent_id == parent_task_id && task.owner_task_id == parent_task_id
            done_cnt += 1 if status == "done"
            failed_cnt += 1 if status == "failed"

            rows = store.transcripts(skey)
            if status == "done"
              done_sessions << skey
              l2_ok = false unless rows.size == 2 && rows.map(&.role) == ["user", "agent"]
            else
              l2_ok = false unless rows.empty?
            end
          end
          {tasks_ok, l2_ok, done_cnt, failed_cnt, expected_sessions, done_sessions}
        end

        # 全表 store.session_keys 跨会话回写扫描 + 实际执行成员结果五段会话键核对
        private def check_sessions_and_crosstalk(store : ::Sebas::Platform::Store::Store,
                                                 parent_session : String,
                                                 expected_sessions : Hash(String, String),
                                                 done_sessions : Set(String),
                                                 member_results : Array(::Sebas::Orchestration::Fork::Executor::MemberResult)) : Tuple(Int64, Bool)
          results_ok = member_results.all? do |res|
            FIVE_SEGMENT_FORK_KEY.matches?(res.session_key) &&
              expected_sessions[res.task_id]? == res.session_key
          end
          results_unique = member_results.map(&.session_key).uniq!.size == member_results.size

          allowed_keys = done_sessions.dup
          allowed_keys << parent_session
          cross_violations = 0_i64
          store.session_keys.each do |key|
            next if allowed_keys.includes?(key)
            cross_violations += store.transcripts(key).size.to_i64
          end

          sessions_ok = results_ok && results_unique && cross_violations == 0 &&
                        expected_sessions.values.all? { |skey| FIVE_SEGMENT_FORK_KEY.matches?(skey) }
          {cross_violations, sessions_ok}
        end

        private def inspect_parent_session(store : ::Sebas::Platform::Store::Store,
                                           parent_session : String,
                                           parent_transcript_lines : Int32) : Tuple(Int32, Bool, Bool, JSON::Any?)
          parent_rows = store.transcripts(parent_session)
          parent_lines_ok = parent_rows.size == parent_transcript_lines + 1

          report_rows = parent_rows.compact_map do |row|
            parsed = JSON.parse(row.content) rescue nil
            (parsed && parsed["type"]?.try(&.as_s?) == "join.report") ? {row.role, parsed} : nil
          end
          l1_count = report_rows.size
          l1_role_ok = l1_count == 1 && report_rows.first[0] == "system"
          {l1_count, l1_role_ok, parent_lines_ok, report_rows.first?.try(&.[1])}
        end

        private def verify_l3_report(store : ::Sebas::Platform::Store::Store,
                                     report : JSON::Any?,
                                     fork_id : String,
                                     mode : String,
                                     member_count : Int32,
                                     expected_sessions : Hash(String, String)) : Bool
          return false unless rep = report
          return false unless rep["fork_id"]?.try(&.as_s?) == fork_id && rep["mode"]?.try(&.as_s?) == mode
          members = rep["members"]?.try(&.as_a?)
          return false unless members && members.size == member_count

          seen_tids = Set(String).new
          all_valid = members.all? { |item| valid_l3_member?(store, item, expected_sessions, seen_tids) }
          all_valid && seen_tids.size == member_count
        end

        private def valid_l3_member?(store : ::Sebas::Platform::Store::Store,
                                     item : JSON::Any,
                                     expected_sessions : Hash(String, String),
                                     seen_tids : Set(String)) : Bool
          tid = item["task_id"]?.try(&.as_s?)
          skey = item["session"]?.try(&.as_s?)
          state = item["state"]?.try(&.as_s?)
          lines = item["lines"]?.try(&.as_i64?)
          return false unless tid && skey && state && lines
          return false if seen_tids.includes?(tid)
          seen_tids << tid
          expected_sessions[tid]? == skey &&
            store.task_status?(tid) == state &&
            store.transcripts(skey).size.to_i64 == lines
        end

        private def record_case_failures(tasks_ok : Bool, sessions_ok : Bool,
                                         cross_violations : Int64, l1_count : Int32,
                                         l1_role_ok : Bool, parent_lines_ok : Bool,
                                         l2_ok : Bool, l3_ok : Bool,
                                         outcome_path : String, expected_outcome : String,
                                         observed_outcome : String, done_cnt : Int32,
                                         failed_cnt : Int32, member_count : Int32,
                                         failures : Array(Sebas::Agents::E2EFailure)) : Nil
          failures << Sebas::Agents::E2EFailure.new("member_tasks_incomplete", "reconcile", "成员任务树缺失或归属不符") unless tasks_ok
          failures << Sebas::Agents::E2EFailure.new("member_sessions_invalid", "reconcile", "成员五段会话键不唯一、格式非法或存在串扰") unless sessions_ok
          if cross_violations > 0
            failures << Sebas::Agents::E2EFailure.new("cross_session_writeback", "reconcile",
              "检测到向非预期会话跨会话回写或 transcript 串扰：#{cross_violations} 行", cross_violations)
          end
          if l1_count != 1
            code = l1_count > 1 ? "duplicate_join_report" : "missing_join_report"
            failures << Sebas::Agents::E2EFailure.new(code, "join_write", "父会话 join.report 条数异常：#{l1_count}")
          elsif !l1_role_ok
            failures << Sebas::Agents::E2EFailure.new("join_report_role_invalid", "join_write", "父会话 join.report 行角色必须为 system")
          end
          failures << Sebas::Agents::E2EFailure.new("parent_transcript_count_mismatch", "reconcile", "父会话 transcript 总行数不等于历史行数 + 1") unless parent_lines_ok
          failures << Sebas::Agents::E2EFailure.new("l2_member_transcripts_invalid", "reconcile", "成员独立 transcript 行数或角色异常") unless l2_ok
          failures << Sebas::Agents::E2EFailure.new("l3_index_triples_invalid", "reconcile", "L1 join.report 成员索引三元组重复、缺失或与 SQLite 事实不符") unless l3_ok
          check_outcome_distribution(outcome_path, expected_outcome, observed_outcome, done_cnt, failed_cnt, member_count, failures)
        end

        private def check_outcome_distribution(outcome_path : String, expected_outcome : String,
                                               observed_outcome : String, done_cnt : Int32,
                                               failed_cnt : Int32, member_count : Int32,
                                               failures : Array(Sebas::Agents::E2EFailure)) : Nil
          if observed_outcome != expected_outcome
            failures << Sebas::Agents::E2EFailure.new("outcome_mismatch", "judge",
              "路径 #{outcome_path} 终态不符：observed=#{observed_outcome} expected=#{expected_outcome}")
          end
          if done_cnt + failed_cnt != member_count
            failures << Sebas::Agents::E2EFailure.new("member_terminal_count_mismatch", "reconcile",
              "终态成员总数不符：done=#{done_cnt} failed=#{failed_cnt} / #{member_count}")
          end
          dist_ok = case outcome_path
                    when "success" then done_cnt == member_count && failed_cnt == 0
                    when "failure" then done_cnt == 0 && failed_cnt == member_count
                    when "partial" then done_cnt > 0 && failed_cnt > 0
                    when "timeout" then done_cnt == 0 && failed_cnt == member_count
                    else                false
                    end
          unless dist_ok
            failures << Sebas::Agents::E2EFailure.new("outcome_member_distribution_mismatch", "reconcile",
              "路径 #{outcome_path} 成员终态分布不符预期：done=#{done_cnt} failed=#{failed_cnt} (members=#{member_count})")
          end
        end

        private def build_stages(stage_totals : Hash(String, Float64),
                                 join_write_ms : Float64,
                                 memo_replay_ms : Float64,
                                 e2e_total_ms : Float64) : StageBreakdown
          snap_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["snapshot"])
          sem_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["semaphore_wait"])
          exec_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["execute"])
          judge_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["judge"])
          jw_ms = Sebas::Agents::E2EReconciler.round3(join_write_ms)
          mr_ms = Sebas::Agents::E2EReconciler.round3(memo_replay_ms)
          total_ms = Sebas::Agents::E2EReconciler.round3(e2e_total_ms)
          sub_sum = snap_ms + sem_ms + exec_ms + judge_ms + jw_ms
          overhead_ms = Sebas::Agents::E2EReconciler.round3(Math.max(total_ms - sub_sum, 0.0))
          StageBreakdown.new(snap_ms, sem_ms, exec_ms, judge_ms, jw_ms, overhead_ms, mr_ms, total_ms)
        end
      end
    end
  end
end
