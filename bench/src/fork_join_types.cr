require "json"
require "../../src/agents/e2e_types"

# fork/join 快照、执行与汇聚基线数据契约类型（M6.6-WP7，#357；契约 runtime-benchmark.md §2、§6）。
# 独立归属 bench/src/，不接入生产 src/main.cr。
module Sebas
  module Bench
    module ForkJoin
      DEFAULT_MEMBER_COUNTS = [1, 3, 8, 16]
      OUTCOME_PATHS         = %w[success failure partial timeout]

      record ForkJoinConfig,
        run_id : String,
        scenario_id : String = "fork-join-v1",
        seed : Int64 = 42_i64,
        member_counts : Array(Int32) = DEFAULT_MEMBER_COUNTS.dup,
        outcome_paths : Array(String) = OUTCOME_PATHS.dup,
        parent_transcript_lines : Int32 = 40,
        snapshot_window : Int32 = 50,
        max_concurrent : Int32 = 3,
        message_bytes : Int32 = 256,
        provider_delay_ms : Int64 = 0_i64,
        rounds_per_case : Int32 = 2,
        rss_sampling : Bool = true do
        def validate! : Nil
          unless Sebas::Agents::E2EConfig.safe_run_id?(run_id)
            raise ArgumentError.new("run_id 非法（仅允许 [A-Za-z0-9][A-Za-z0-9._-]{0,127} 且禁含 .. 或路径分隔符）")
          end
          raise ArgumentError.new("scenario_id 不能为空") if scenario_id.strip.empty?
          raise ArgumentError.new("member_counts 不能为空") if member_counts.empty?
          raise ArgumentError.new("member_counts 全部必须为正整数") if member_counts.any? { |cnt| cnt <= 0 }
          raise ArgumentError.new("member_counts 不得重复") if member_counts.uniq.size != member_counts.size
          raise ArgumentError.new("outcome_paths 不能为空") if outcome_paths.empty?
          unless outcome_paths.all? { |path| OUTCOME_PATHS.includes?(path) }
            raise ArgumentError.new("outcome_paths 仅允许 #{OUTCOME_PATHS.join("/")}")
          end
          if outcome_paths.includes?("partial") && member_counts.all? { |cnt| cnt < 2 }
            raise ArgumentError.new("partial 路径至少需要一个 member_count >= 2（单成员无法构成部分完成）")
          end
          validate_limits!
        end

        private def validate_limits! : Nil
          raise ArgumentError.new("parent_transcript_lines 必须为非负整数") if parent_transcript_lines < 0
          raise ArgumentError.new("snapshot_window 必须为正整数") unless snapshot_window > 0
          raise ArgumentError.new("max_concurrent 必须为正整数") unless max_concurrent > 0
          raise ArgumentError.new("message_bytes 必须为非负整数") if message_bytes < 0
          raise ArgumentError.new("provider_delay_ms 必须为非负整数") if provider_delay_ms < 0
          raise ArgumentError.new("rounds_per_case 必须为正整数") unless rounds_per_case > 0
        end
      end

      # fork/join 分段耗时（ms，同进程单调时钟域）：
      # total_ms 为包裹 Executor#run + 首次 JoinWriter#write 的真实端到端单调时钟耗时，
      # dispatch_overhead_ms 承载派发期建任务/建 expectation/timeout 预取消等控制面开销。
      record StageBreakdown,
        snapshot_ms : Float64,
        semaphore_wait_ms : Float64,
        execute_ms : Float64,
        judge_ms : Float64,
        join_write_ms : Float64,
        dispatch_overhead_ms : Float64,
        memo_replay_ms : Float64,
        total_ms : Float64 do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "snapshot_ms", snapshot_ms
            json.field "semaphore_wait_ms", semaphore_wait_ms
            json.field "execute_ms", execute_ms
            json.field "judge_ms", judge_ms
            json.field "join_write_ms", join_write_ms
            json.field "dispatch_overhead_ms", dispatch_overhead_ms
            json.field "memo_replay_ms", memo_replay_ms
            json.field "total_ms", total_ms
          end
        end
      end

      # 能力衰减与 L3 审批边界验证结果（验收③：绝不被 benchmark 绕过）
      record BoundaryAudit,
        default_readonly_effective : Array(String),
        default_readonly_ok : Bool,
        persisted_payload_grant_ok : Bool,
        escalation_stripped : Array(String),
        escalation_stripped_ok : Bool,
        l3_unattended_denied_ok : Bool,
        l3_side_effects_executed : Int32,
        passed : Bool do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "default_readonly_effective", default_readonly_effective
            json.field "default_readonly_ok", default_readonly_ok
            json.field "persisted_payload_grant_ok", persisted_payload_grant_ok
            json.field "escalation_stripped", escalation_stripped
            json.field "escalation_stripped_ok", escalation_stripped_ok
            json.field "l3_unattended_denied_ok", l3_unattended_denied_ok
            json.field "l3_side_effects_executed", l3_side_effects_executed
            json.field "passed", passed
          end
        end
      end

      # 单次（成员数 × 路径 × 轮次）实测记录与三层回写/跨会话隔离全量对账
      record ForkCaseAttempt,
        member_count : Int32,
        outcome_path : String, # success | failure | partial | timeout
        round : Int32,
        fork_id : String,
        mode : String,
        expected_outcome : String,
        observed_outcome : String,
        done_members : Int32,
        failed_members : Int32,
        stages : StageBreakdown,
        member_tasks_complete : Bool,
        member_sessions_valid : Bool,
        cross_session_violations : Int64,
        l1_join_report_count : Int32,
        l2_member_transcripts_valid : Bool,
        l3_index_triples_valid : Bool,
        memo_replay_duplicate_ok : Bool,
        recover_idempotent_ok : Bool,
        boundary : BoundaryAudit,
        sqlite_delta_bytes : Int64,
        correctness_passed : Bool,
        failures : Array(Sebas::Agents::E2EFailure) do
        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "member_count", member_count
            json.field "outcome_path", outcome_path
            json.field "round", round
            json.field "fork_id", fork_id
            json.field "mode", mode
            json.field "expected_outcome", expected_outcome
            json.field "observed_outcome", observed_outcome
            json.field "done_members", done_members
            json.field "failed_members", failed_members
            json.field "stages", stages
            json.field "member_tasks_complete", member_tasks_complete
            json.field "member_sessions_valid", member_sessions_valid
            json.field "cross_session_violations", cross_session_violations
            json.field "l1_join_report_count", l1_join_report_count
            json.field "l2_member_transcripts_valid", l2_member_transcripts_valid
            json.field "l3_index_triples_valid", l3_index_triples_valid
            json.field "memo_replay_duplicate_ok", memo_replay_duplicate_ok
            json.field "recover_idempotent_ok", recover_idempotent_ok
            json.field "boundary", boundary
            json.field "sqlite_delta_bytes", sqlite_delta_bytes
            json.field "correctness_passed", correctness_passed
            json.field "failures", failures
          end
        end
      end

      # 完整 fork/join 基线运行产出（对齐 bench/schema/result-v1.schema.json）
      record ForkJoinResult,
        run_id : String,
        scenario_id : String,
        measured : Bool,
        correctness_passed : Bool,
        provider_delay_ms : Int64,
        zero_delay_control : Bool,
        max_concurrent : Int32,
        member_counts : Array(Int32),
        outcome_paths_tested : Array(String),
        outcome_paths_untested : Array(String),
        total_cases : Int64,
        total_members_processed : Int64,
        total_duration_ms : Float64,
        throughput_cases_per_sec : Float64?,
        latency_ms : Sebas::Agents::E2ELatencyPercentiles,
        resources : Sebas::Agents::ResourceSamples,
        attempts : Array(ForkCaseAttempt),
        measurement : Hash(String, ::JSON::Any),
        failures : Array(Sebas::Agents::E2EFailure) do
        def summary_hash : Hash(String, ::JSON::Any)
          {
            "measured"               => ::JSON::Any.new(measured),
            "correctness_passed"     => ::JSON::Any.new(correctness_passed),
            "admitted"               => ::JSON::Any.new(total_members_processed),
            "completed"              => ::JSON::Any.new(total_members_processed),
            "rejected"               => ::JSON::Any.new(0_i64),
            "errors"                 => ::JSON::Any.new(failures.size.to_i64),
            "drain_time_ms"          => ::JSON::Any.new(total_duration_ms),
            "throughput_msg_per_sec" => throughput_cases_per_sec ? ::JSON::Any.new(throughput_cases_per_sec.as(Float64)) : ::JSON::Any.new(nil),
            "latency_ms"             => ::JSON.parse(latency_ms.to_json),
          }
        end

        def events_jsonl : String
          String.build do |io|
            attempts.each do |att|
              att.to_json(io)
              io << '\n'
            end
          end
        end

        def to_json(json : ::JSON::Builder) : Nil
          json.object do
            json.field "run_id", run_id
            json.field "scenario_id", scenario_id
            json.field "fork_profile" do
              json.object do
                json.field "member_counts", member_counts
                json.field "max_concurrent", max_concurrent
                json.field "provider_delay_ms", provider_delay_ms
                json.field "zero_delay_control", zero_delay_control
                json.field "outcome_paths_tested", outcome_paths_tested
                json.field "outcome_paths_untested", outcome_paths_untested
                json.field "total_cases", total_cases
                json.field "total_members_processed", total_members_processed
              end
            end
            json.field "measurement", measurement
            json.field "summary", summary_hash
            json.field "failures", failures
            json.field "resources", resources
            json.field "attempts", attempts
          end
        end
      end
    end
  end
end
