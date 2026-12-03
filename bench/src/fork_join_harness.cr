require "json"
require "../../src/platform/store/store"
require "../../src/platform/store/expectations_store"
require "../../src/agents/pool"
require "../../src/agents/e2e_reconciler"
require "../../src/sessions/scheduling/stage_clock"
require "../../src/providers/providers"
require "../../src/providers/fake_provider"
require "../../src/channels/registry"
require "../../src/tools/registry"
require "../../src/tools/executor"
require "../../src/orchestration/approvals/approvals"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"
require "../../src/orchestration/fork/executor"
require "./fork_join_types"

# fork/join 快照、执行、汇聚与回写基线执行器（M6.6-WP7，#357；契约 runtime-benchmark.md §2、§6）。
# 独立归属 bench/src/，使用真实生产组件（SnapshotBuilder / Executor / Expectations / JoinWriter /
# Capability / Approvals::Center / Tools::Executor / FakeProvider / Store）。
module Sebas
  module Bench
    module ForkJoin
      # 仅基准边界核验用 L3 不可逆工具：用于证实无人值守分身上下文恒被 Approvals 门拒绝且零执行
      private class ProbeIrreversibleTool < ::Sebas::Tools::Tool
        @executions = Atomic(Int32).new(0)

        def initialize
          super("bench.irreversible_probe", "Benchmark L3 approval boundary probe",
            ::Sebas::Tools::ReplaySemantics::Effectful, ::Sebas::Tools::Risk::High,
            ::Sebas::Tools::SideEffect::Irreversible)
        end

        def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
          @executions.add(1)
          ::Sebas::Tools::ToolResult.success("executed")
        end

        def execution_count : Int32
          @executions.get
        end
      end

      class Harness
        def run(config : ForkJoinConfig, work_root : Path,
                extra_post_case_hook : (Int32, String, Int32, ::Sebas::Platform::Store::Store, String, String -> Nil)? = nil) : ForkJoinResult
          config.validate!
          Dir.mkdir_p(work_root)

          rss_start, rss_reason = Sebas::Agents::E2EReconciler.sample_rss(config.rss_sampling)
          attempts = [] of ForkCaseAttempt
          all_failures = [] of Sebas::Agents::E2EFailure
          total_sqlite_delta = 0_i64
          total_members = 0_i64
          sweep_start = ::Time.instant

          config.member_counts.each do |member_count|
            config.outcome_paths.each do |path|
              config.rounds_per_case.times do |round_idx|
                att = run_single_case(config, work_root, member_count, path, round_idx + 1, extra_post_case_hook)
                attempts << att
                total_sqlite_delta += att.sqlite_delta_bytes
                total_members += member_count.to_i64
                att.failures.each { |failure| all_failures << failure }
              end
            end
          end

          total_duration_ms = Sebas::Agents::E2EReconciler.round3((::Time.instant - sweep_start).total_milliseconds)
          rss_end, _ = Sebas::Agents::E2EReconciler.sample_rss(config.rss_sampling)
          rss_delta = (rss_start && rss_end) ? Sebas::Agents::E2EReconciler.round3(rss_end - rss_start) : nil

          lat_pct = Sebas::Agents::E2EReconciler.percentiles(attempts.map(&.stages.total_ms))
          tp = total_duration_ms > 0.0 ? Sebas::Agents::E2EReconciler.round3(attempts.size.to_f64 / (total_duration_ms / 1000.0)) : nil
          untested = OUTCOME_PATHS.reject { |path| config.outcome_paths.includes?(path) }

          measurement = {
            "clock_domain"            => ::JSON::Any.new(Sebas::Sessions::Scheduling::CLOCK_DOMAIN_MONOTONIC),
            "cross_process_merged"    => ::JSON::Any.new(false),
            "sample_retention_policy" => ::JSON::Any.new("keep_last_5"),
            "raw_samples_in_git"      => ::JSON::Any.new(false),
            "event_sample_count"      => ::JSON::Any.new(attempts.size.to_i64),
            "sampler_failures"        => ::JSON::Any.new([] of ::JSON::Any),
          } of String => ::JSON::Any

          ForkJoinResult.new(
            run_id: config.run_id,
            scenario_id: config.scenario_id,
            measured: !attempts.empty?,
            correctness_passed: attempts.all?(&.correctness_passed) && all_failures.empty?,
            provider_delay_ms: config.provider_delay_ms,
            zero_delay_control: config.provider_delay_ms.zero?,
            max_concurrent: config.max_concurrent,
            member_counts: config.member_counts,
            outcome_paths_tested: config.outcome_paths,
            outcome_paths_untested: untested,
            total_cases: attempts.size.to_i64,
            total_members_processed: total_members,
            total_duration_ms: total_duration_ms,
            throughput_cases_per_sec: tp,
            latency_ms: lat_pct,
            resources: Sebas::Agents::ResourceSamples.new(
              rss_start_mb: rss_start.try { |val| Sebas::Agents::E2EReconciler.round3(val) },
              rss_end_mb: rss_end.try { |val| Sebas::Agents::E2EReconciler.round3(val) },
              rss_delta_mb: rss_delta,
              rss_missing_reason: rss_reason,
              sqlite_db_start_bytes: 0_i64,
              sqlite_db_end_bytes: total_sqlite_delta,
              sqlite_wal_start_bytes: 0_i64,
              sqlite_wal_end_bytes: 0_i64,
              sqlite_total_start_bytes: 0_i64,
              sqlite_total_end_bytes: total_sqlite_delta,
              sqlite_delta_bytes: total_sqlite_delta
            ),
            attempts: attempts,
            measurement: measurement,
            failures: all_failures
          )
        end

        private def run_single_case(config : ForkJoinConfig,
                                    work_root : Path,
                                    member_count : Int32,
                                    outcome_path : String,
                                    round : Int32,
                                    extra_post_case_hook : (Int32, String, Int32, ::Sebas::Platform::Store::Store, String, String -> Nil)?) : ForkCaseAttempt
          case_dir = work_root / "m#{member_count}-#{outcome_path}-r#{round}"
          Dir.mkdir_p(case_dir)
          db_path = case_dir / "bench.db"
          clean_sqlite_files(db_path)

          store = ::Sebas::Platform::Store::Store.new(db_path)
          begin
            execute_case_with_store(config, store, db_path, member_count, outcome_path, round, extra_post_case_hook)
          ensure
            store.close
          end
        end

        private def execute_case_with_store(config : ForkJoinConfig,
                                            store : ::Sebas::Platform::Store::Store,
                                            db_path : Path,
                                            member_count : Int32,
                                            outcome_path : String,
                                            round : Int32,
                                            extra_post_case_hook : (Int32, String, Int32, ::Sebas::Platform::Store::Store, String, String -> Nil)?) : ForkCaseAttempt
          parent_task_id = "#{config.run_id}:parent:m#{member_count}:#{outcome_path}:r#{round}"
          parent_session = ::Sebas::Agents.session_key("bench", "acc0", "local", "fork-parent-#{member_count}-#{outcome_path}-#{round}")
          store.create_task(parent_task_id, "fork_parent")
          seed_parent_transcripts(store, parent_session, config.parent_transcript_lines, config.message_bytes)

          db_start, wal_start = Sebas::Agents::E2EReconciler.sample_sqlite_sizes(db_path)
          expectations = ::Sebas::Orchestration::Fork::Expectations.new(store)
          writer = ::Sebas::Orchestration::Fork::JoinWriter.new(store)
          approvals = ::Sebas::Orchestration::Approvals::Center.new(store)

          shared_provider = build_provider(config, outcome_path)
          mode, deadline_sec, expected_outcome = case_params(outcome_path)

          stage_totals = Hash(String, Float64).new(0.0)
          executor = ::Sebas::Orchestration::Fork::Executor.new(
            store, expectations,
            -> { shared_provider.as(::Sebas::Providers::Provider) },
            max_concurrent: config.max_concurrent,
            approvals: approvals,
            auto_join_write: false
          )
          executor.stage_observer = ->(stage : String, elapsed : Float64) do
            stage_totals[stage] = stage_totals[stage] + elapsed
            nil
          end

          input = ::Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
            task: "fork-bench task (#{outcome_path}, m=#{member_count}, r=#{round})",
            count: member_count,
            window: config.snapshot_window,
            include: nil,
            tools: nil, # 保持默认只读衰减，绝不绕过
            role: "analyst",
            mode: mode,
            deadline: deadline_sec
          )

          fork_id, _results = executor.run_with_fork_id(
            parent_task_id, parent_session, "bench", "Benchmark parent persona", "Read-only skills", input
          )

          # 显式分段计时 JoinWriter#write（首写 Written）与 memo 重放（二次 Duplicate + recover=0）
          t_w0 = ::Time.instant
          first_write = writer.write(fork_id)
          join_write_ms = (::Time.instant - t_w0).total_milliseconds

          t_r0 = ::Time.instant
          second_write = writer.write(fork_id)
          recovered = expectations.recover
          memo_replay_ms = (::Time.instant - t_r0).total_milliseconds

          extra_post_case_hook.try(&.call(member_count, outcome_path, round, store, parent_session, fork_id))

          db_end, wal_end = Sebas::Agents::E2EReconciler.sample_sqlite_sizes(db_path)
          sqlite_delta = (db_end + wal_end) - (db_start + wal_start)

          boundary = verify_boundaries(store, executor, fork_id)
          failures = [] of Sebas::Agents::E2EFailure
          if first_write != ::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Written
            failures << Sebas::Agents::E2EFailure.new("join_write_not_written", "join_write",
              "首次 JoinWriter#write 未返回 Written：#{first_write}")
          end
          memo_dup_ok = second_write == ::Sebas::Orchestration::Fork::JoinWriter::WriteResult::Duplicate
          unless memo_dup_ok
            failures << Sebas::Agents::E2EFailure.new("memo_replay_not_duplicate", "memo_replay",
              "二次 JoinWriter#write 未被 memo 短路为 Duplicate：#{second_write}")
          end
          recover_ok = recovered == 0
          unless recover_ok
            failures << Sebas::Agents::E2EFailure.new("recover_mutated_settled", "memo_replay",
              "终态 expectation 恢复扫描发生非预期迁移：#{recovered}")
          end
          unless boundary.passed
            failures << Sebas::Agents::E2EFailure.new("boundary_bypassed", "security_boundary",
              "能力衰减或 L3 审批边界校验未通过")
          end

          reconcile_case(
            store: store, parent_task_id: parent_task_id, parent_session: parent_session,
            fork_id: fork_id, member_count: member_count, outcome_path: outcome_path,
            round: round, mode: mode, expected_outcome: expected_outcome,
            stage_totals: stage_totals, join_write_ms: join_write_ms, memo_replay_ms: memo_replay_ms,
            memo_dup_ok: memo_dup_ok, recover_ok: recover_ok, boundary: boundary,
            sqlite_delta: sqlite_delta, failures: failures
          )
        end

        private def reconcile_case(store : ::Sebas::Platform::Store::Store,
                                   parent_task_id : String,
                                   parent_session : String,
                                   fork_id : String,
                                   member_count : Int32,
                                   outcome_path : String,
                                   round : Int32,
                                   mode : String,
                                   expected_outcome : String,
                                   stage_totals : Hash(String, Float64),
                                   join_write_ms : Float64,
                                   memo_replay_ms : Float64,
                                   memo_dup_ok : Bool,
                                   recover_ok : Bool,
                                   boundary : BoundaryAudit,
                                   sqlite_delta : Int64,
                                   failures : Array(Sebas::Agents::E2EFailure)) : ForkCaseAttempt
          tasks_ok, sessions_ok, l2_ok, done_cnt, failed_cnt, expected_sessions = inspect_member_tasks(
            store, parent_task_id, fork_id, member_count
          )

          # 2. 核验 L1 父会话 join.report 与 L3 成员索引三元组
          parent_rows = store.transcripts(parent_session)
          reports = parent_rows.compact_map do |row|
            parsed = JSON.parse(row.content) rescue nil
            (parsed && parsed["type"]?.try(&.as_s?) == "join.report") ? parsed : nil
          end
          l1_count = reports.size
          report = reports.first?
          observed_outcome = report.try(&.["outcome"]?.try(&.as_s?)) || "missing"

          l3_ok = verify_l3_report(store, report, fork_id, mode, member_count, expected_sessions)
          record_case_failures(
            tasks_ok, sessions_ok, l1_count, l2_ok, l3_ok,
            outcome_path, expected_outcome, observed_outcome, done_cnt, failed_cnt, member_count, failures
          )

          snap_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["snapshot"])
          sem_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["semaphore_wait"])
          exec_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["execute"])
          judge_ms = Sebas::Agents::E2EReconciler.round3(stage_totals["judge"])
          jw_ms = Sebas::Agents::E2EReconciler.round3(join_write_ms)
          mr_ms = Sebas::Agents::E2EReconciler.round3(memo_replay_ms)
          total_ms = Sebas::Agents::E2EReconciler.round3(snap_ms + sem_ms + exec_ms + judge_ms + jw_ms)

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
            stages: StageBreakdown.new(snap_ms, sem_ms, exec_ms, judge_ms, jw_ms, mr_ms, total_ms),
            member_tasks_complete: tasks_ok,
            member_sessions_valid: sessions_ok,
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
                                         member_count : Int32) : Tuple(Bool, Bool, Bool, Int32, Int32, Hash(String, String))
          tasks_ok = true
          l2_ok = true
          done_cnt = 0
          failed_cnt = 0
          expected_sessions = Hash(String, String).new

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
              l2_ok = false unless rows.size == 2 && rows.map(&.role) == ["user", "agent"]
            else
              l2_ok = false unless rows.empty?
            end
          end
          sessions_ok = expected_sessions.values.uniq!.size == member_count
          {tasks_ok, sessions_ok, l2_ok, done_cnt, failed_cnt, expected_sessions}
        end

        private def verify_l3_report(store : ::Sebas::Platform::Store::Store,
                                     report : JSON::Any?,
                                     fork_id : String,
                                     mode : String,
                                     member_count : Int32,
                                     expected_sessions : Hash(String, String)) : Bool
          return false unless rep = report
          return false unless rep["fork_id"]?.try(&.as_s?) == fork_id
          return false unless rep["mode"]?.try(&.as_s?) == mode
          members = rep["members"]?.try(&.as_a?)
          return false unless members && members.size == member_count

          members.all? do |item|
            tid = item["task_id"]?.try(&.as_s?)
            skey = item["session"]?.try(&.as_s?)
            state = item["state"]?.try(&.as_s?)
            lines = item["lines"]?.try(&.as_i64?)
            next false unless tid && skey && state && lines
            expected_sessions[tid]? == skey &&
              store.task_status?(tid) == state &&
              store.transcripts(skey).size.to_i64 == lines
          end
        end

        private def record_case_failures(tasks_ok : Bool, sessions_ok : Bool,
                                         l1_count : Int32, l2_ok : Bool, l3_ok : Bool,
                                         outcome_path : String, expected_outcome : String,
                                         observed_outcome : String, done_cnt : Int32,
                                         failed_cnt : Int32, member_count : Int32,
                                         failures : Array(Sebas::Agents::E2EFailure)) : Nil
          failures << Sebas::Agents::E2EFailure.new("member_tasks_incomplete", "reconcile", "成员任务树缺失或归属不符") unless tasks_ok
          failures << Sebas::Agents::E2EFailure.new("member_sessions_invalid", "reconcile", "成员五段会话键不唯一或格式不符") unless sessions_ok
          if l1_count != 1
            code = l1_count > 1 ? "duplicate_join_report" : "missing_join_report"
            failures << Sebas::Agents::E2EFailure.new(code, "join_write", "父会话 join.report 条数异常：#{l1_count}")
          end
          failures << Sebas::Agents::E2EFailure.new("l2_member_transcripts_invalid", "reconcile", "成员独立 transcript 行数或角色异常") unless l2_ok
          failures << Sebas::Agents::E2EFailure.new("l3_index_triples_invalid", "reconcile", "L1 join.report 成员索引三元组与 SQLite 事实不符") unless l3_ok
          if observed_outcome != expected_outcome
            failures << Sebas::Agents::E2EFailure.new("outcome_mismatch", "judge",
              "路径 #{outcome_path} 终态不符：observed=#{observed_outcome} expected=#{expected_outcome}")
          end
          if done_cnt + failed_cnt != member_count
            failures << Sebas::Agents::E2EFailure.new("member_terminal_count_mismatch", "reconcile",
              "终态成员总数不符：done=#{done_cnt} failed=#{failed_cnt} / #{member_count}")
          end
        end

        # 能力衰减与 L3 审批边界验证（验收③：绝不被 benchmark 绕过）
        private def verify_boundaries(store : ::Sebas::Platform::Store::Store,
                                      executor : ::Sebas::Orchestration::Fork::Executor,
                                      fork_id : String) : BoundaryAudit
          default_grant = executor.last_grant
          eff = default_grant ? default_grant.effective : [] of String
          rem = default_grant ? default_grant.removed : [] of String
          default_ok = eff == ::Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY && rem.empty?

          esc_grant = ::Sebas::Orchestration::Fork::Capability.resolve(
            %w[memory.search fork file.write],
            %w[memory.search session.read]
          )
          esc_ok = esc_grant.effective == %w[memory.search] && esc_grant.removed.sort == %w[file.write fork]

          probe_tool = ProbeIrreversibleTool.new
          tools_reg = ::Sebas::Tools::Registry.new
          tools_reg.register(probe_tool)
          tool_exec = ::Sebas::Tools::Executor.new(tools_reg, ::Sebas::Channels::Registry.new)
          member_key = ::Sebas::Agents.session_key("bench", "internal", "fork", "#{fork_id}:1")
          member_ctx = executor.member_context(member_key, "l3-probe:#{fork_id}")
          res = tool_exec.run("bench.irreversible_probe", JSON.parse(%({"target": "prod"})), member_ctx)
          l3_denied = !res.ok? && probe_tool.execution_count == 0

          BoundaryAudit.new(
            default_readonly_effective: eff,
            default_readonly_ok: default_ok,
            escalation_stripped: esc_grant.removed,
            escalation_stripped_ok: esc_ok,
            l3_unattended_denied_ok: l3_denied,
            l3_side_effects_executed: probe_tool.execution_count,
            passed: default_ok && esc_ok && l3_denied
          )
        end

        private def build_provider(config : ForkJoinConfig, outcome_path : String) : ::Sebas::Providers::FakeProvider
          provider = ::Sebas::Providers::FakeProvider.new("fake/fork-join", [] of String)
          provider.delay = config.provider_delay_ms.milliseconds
          case outcome_path
          when "failure" then provider.failure_every = 1
          when "partial" then provider.failure_every = 2
          else                provider.failure_every = nil
          end
          provider
        end

        private def case_params(outcome_path : String) : Tuple(String, Int32, String)
          case outcome_path
          when "success" then {"all", 3600, "settled"}
          when "failure" then {"all", 3600, "failed"}
          when "partial" then {"allSettled", 3600, "settled"}
          when "timeout" then {"any", 0, "expired"}
          else
            raise ArgumentError.new("unsupported outcome_path=#{outcome_path}")
          end
        end

        private def seed_parent_transcripts(store : ::Sebas::Platform::Store::Store,
                                            parent_session : String,
                                            lines : Int32,
                                            message_bytes : Int32) : Nil
          body = "parent-ctx:" + ("x" * Math.max(message_bytes - 16, 0))
          lines.times do |idx|
            role = idx.even? ? "user" : "agent"
            store.append_transcript(parent_session, role, "#{body}:#{idx}")
          end
        end

        private def clean_sqlite_files(db_path : Path) : Nil
          [db_path.to_s, "#{db_path}-wal", "#{db_path}-shm"].each do |target|
            File.delete(target) if File.file?(target)
          end
        end
      end
    end
  end
end
