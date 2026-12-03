require "json"
require "../../src/platform/store/store"
require "../../src/channels/base"
require "../../src/channels/registry"
require "../../src/tools/registry"
require "../../src/tools/executor"
require "../../src/providers/fake_provider"
require "../../src/agents/pool"
require "../../src/agents/e2e_reconciler"
require "../../src/sessions/scheduling/stage_clock"
require "../../src/orchestration/approvals/approvals"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"
require "../../src/orchestration/fork/executor"
require "./fork_join_types"
require "./fork_join_reconciler"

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
              # 单成员数学上无法产生混合 done/failed 的部分完成；仅对 member_count >= 2 执行 partial
              next if path == "partial" && member_count < 2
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
          tested, untested = classify_outcome_paths(config, attempts)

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
            outcome_paths_tested: tested,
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

        # partial 仅在存在 member_count >= 2 的尝试时才算已实测（单成员无法构成部分完成）
        private def classify_outcome_paths(config : ForkJoinConfig,
                                           attempts : Array(ForkCaseAttempt)) : Tuple(Array(String), Array(String))
          tested = OUTCOME_PATHS.select do |path|
            relevant = attempts.select(&.outcome_path.==(path))
            next false if relevant.empty?
            path == "partial" ? relevant.any? { |att| att.member_count >= 2 } : true
          end
          untested = OUTCOME_PATHS.reject { |path| tested.includes?(path) }
          {tested, untested}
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

          # 真实端到端单调时钟：包裹 Executor#run + 首次 JoinWriter#write（含全部派发控制面开销）
          e2e_start = ::Time.instant
          fork_id, member_results = executor.run_with_fork_id(
            parent_task_id, parent_session, "bench", "Benchmark parent persona", "Read-only skills", input
          )
          t_w0 = ::Time.instant
          first_write = writer.write(fork_id)
          join_write_ms = (::Time.instant - t_w0).total_milliseconds
          e2e_total_ms = (::Time.instant - e2e_start).total_milliseconds

          t_r0 = ::Time.instant
          second_write = writer.write(fork_id)
          recovered = expectations.recover
          memo_replay_ms = (::Time.instant - t_r0).total_milliseconds

          extra_post_case_hook.try(&.call(member_count, outcome_path, round, store, parent_session, fork_id))

          db_end, wal_end = Sebas::Agents::E2EReconciler.sample_sqlite_sizes(db_path)
          sqlite_delta = (db_end + wal_end) - (db_start + wal_start)

          boundary = verify_boundaries(store, executor, fork_id, member_results)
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

          Reconciler.reconcile_case(
            store: store,
            parent_task_id: parent_task_id,
            parent_session: parent_session,
            parent_transcript_lines: config.parent_transcript_lines,
            fork_id: fork_id,
            member_count: member_count,
            outcome_path: outcome_path,
            round: round,
            mode: mode,
            expected_outcome: expected_outcome,
            member_results: member_results,
            stage_totals: stage_totals,
            join_write_ms: join_write_ms,
            memo_replay_ms: memo_replay_ms,
            e2e_total_ms: e2e_total_ms,
            memo_dup_ok: memo_dup_ok,
            recover_ok: recover_ok,
            boundary: boundary,
            sqlite_delta: sqlite_delta,
            failures: failures
          )
        end

        # 能力衰减与 L3 审批边界验证（验收③：绝不被 benchmark 绕过）。
        # 同时交叉核对成员任务持久化 payload 的 tools_effective / tools_removed 与内存态 last_grant 一致。
        private def verify_boundaries(store : ::Sebas::Platform::Store::Store,
                                      executor : ::Sebas::Orchestration::Fork::Executor,
                                      fork_id : String,
                                      member_results : Array(::Sebas::Orchestration::Fork::Executor::MemberResult)) : BoundaryAudit
          default_grant = executor.last_grant
          eff = default_grant ? default_grant.effective : [] of String
          rem = default_grant ? default_grant.removed : [] of String
          default_ok = eff == ::Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY && rem.empty?
          payload_ok = verify_persisted_grant(store, "#{fork_id}:1", default_grant)

          esc_grant = ::Sebas::Orchestration::Fork::Capability.resolve(
            %w[memory.search fork file.write],
            %w[memory.search session.read]
          )
          esc_ok = esc_grant.effective == %w[memory.search] && esc_grant.removed.sort == %w[file.write fork]

          l3_denied, l3_execs = verify_l3_approval_gate(executor, fork_id, member_results)

          BoundaryAudit.new(
            default_readonly_effective: eff,
            default_readonly_ok: default_ok,
            persisted_payload_grant_ok: payload_ok,
            escalation_stripped: esc_grant.removed,
            escalation_stripped_ok: esc_ok,
            l3_unattended_denied_ok: l3_denied,
            l3_side_effects_executed: l3_execs,
            passed: default_ok && payload_ok && esc_ok && l3_denied
          )
        end

        private def verify_persisted_grant(store : ::Sebas::Platform::Store::Store,
                                           task_id : String,
                                           grant : ::Sebas::Orchestration::Fork::Capability::Grant?) : Bool
          return false unless grant
          raw = store.task_payload(task_id)
          return false unless raw
          data = JSON.parse(raw).as_h?
          return false unless data
          persisted_eff = data["tools_effective"]?.try(&.as_a?).try(&.map(&.as_s)) || [] of String
          persisted_rem = data["tools_removed"]?.try(&.as_a?).try(&.map(&.as_s)) || [] of String
          persisted_eff == grant.effective && persisted_rem == grant.removed
        end

        private def verify_l3_approval_gate(executor : ::Sebas::Orchestration::Fork::Executor,
                                            fork_id : String,
                                            member_results : Array(::Sebas::Orchestration::Fork::Executor::MemberResult)) : Tuple(Bool, Int32)
          probe_tool = ProbeIrreversibleTool.new
          tools_reg = ::Sebas::Tools::Registry.new
          tools_reg.register(probe_tool)
          tool_exec = ::Sebas::Tools::Executor.new(tools_reg, ::Sebas::Channels::Registry.new)
          member_key = member_results.first?.try(&.session_key) ||
                       ::Sebas::Agents.session_key("bench", "internal", "fork", "#{fork_id}:1")
          member_ctx = executor.member_context(member_key, "l3-probe:#{fork_id}")
          res = tool_exec.run("bench.irreversible_probe", JSON.parse(%({"target": "prod"})), member_ctx)
          err = res.error.to_s
          denied = !res.ok? && err.includes?("approval denied") && err.includes?("unattended") &&
                   probe_tool.execution_count == 0
          {denied, probe_tool.execution_count}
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
