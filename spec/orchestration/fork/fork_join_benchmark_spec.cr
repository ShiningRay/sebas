require "spec"
require "file_utils"
require "json"
require "../../../bench/src/fork_join_harness"

private def with_fj_temp_dir(tag : String, & : Path -> Nil) : Nil
  dir = Path[Dir.tempdir, "sebas-fork-join-bench-spec-#{tag}-#{Process.pid}-#{Random.rand(1_000_000)}"]
  FileUtils.rm_rf(dir) if Dir.exists?(dir)
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir) if Dir.exists?(dir)
  end
end

describe Sebas::Bench::ForkJoin::Harness do
  it "Fork::Executor#stage_observer 默认 nil 零开销，挂载后精确区分 snapshot/semaphore_wait/execute/judge/join_write 五段" do
    with_fj_temp_dir("observer") do |dir|
      store = Sebas::Platform::Store::Store.new(dir / "bench.db")
      begin
        expectations = Sebas::Orchestration::Fork::Expectations.new(store)
        store.create_task("parent-obs", "fork_parent")
        parent_session = "agent:main:acc:local:parent-obs"
        3.times { |idx| store.append_transcript(parent_session, "user", "ctx-#{idx}") }

        executor = Sebas::Orchestration::Fork::Executor.new(
          store, expectations,
          -> { Sebas::Providers::FakeProvider.new("fake", ["done"]).as(Sebas::Providers::Provider) },
          max_concurrent: 2,
          auto_join_write: true
        )
        executor.stage_observer.should be_nil

        seen = Hash(String, Int32).new(0)
        executor.stage_observer = ->(stage : String, elapsed_ms : Float64) do
          elapsed_ms.should be >= 0.0
          seen[stage] = seen[stage] + 1
          nil
        end

        input = Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
          task: "obs task", count: 2, window: 10, include: nil,
          tools: nil, role: nil, mode: "all", deadline: 3600
        )
        executor.run("parent-obs", parent_session, "main", "persona", "", input)

        seen["snapshot"].should eq(3) # 1 次 frozen_transcripts + 2 次 SnapshotBuilder.build
        seen["semaphore_wait"].should eq(2)
        seen["execute"].should eq(2)
        seen["judge"].should eq(3) # 2 次成员后 + 1 次终判
        seen["join_write"].should eq(1)
      ensure
        store.close
      end
    end
  end

  it "四路径全覆盖（success/failure/partial/timeout）× 多成员数：三层回写、memo 幂等、默认只读衰减与 L3 审批边界全通过" do
    with_fj_temp_dir("full-matrix") do |work_root|
      cfg = Sebas::Bench::ForkJoin::ForkJoinConfig.new(
        run_id: "spec-fj-matrix",
        scenario_id: "fork-join-v1",
        seed: 42_i64,
        member_counts: [1, 3, 6],
        outcome_paths: %w[success failure partial timeout],
        parent_transcript_lines: 12,
        snapshot_window: 20,
        max_concurrent: 3,
        provider_delay_ms: 0_i64,
        rounds_per_case: 1
      )

      res = Sebas::Bench::ForkJoin::Harness.new.run(cfg, work_root)
      res.measured.should be_true
      res.correctness_passed.should be_true
      res.failures.should be_empty
      res.outcome_paths_tested.should eq(%w[success failure partial timeout])
      res.outcome_paths_untested.should be_empty
      res.attempts.size.should eq(11) # m=1 跳过 partial（3 路径）+ m=3/6 各 4 路径 = 11

      res.attempts.each do |att|
        att.correctness_passed.should be_true
        att.member_tasks_complete.should be_true
        att.member_sessions_valid.should be_true
        att.cross_session_violations.should eq(0)
        att.l1_join_report_count.should eq(1)
        att.l2_member_transcripts_valid.should be_true
        att.l3_index_triples_valid.should be_true
        att.memo_replay_duplicate_ok.should be_true
        att.recover_idempotent_ok.should be_true
        att.boundary.passed.should be_true
        att.boundary.default_readonly_effective.should eq(%w[memory.search session.read])
        att.boundary.persisted_payload_grant_ok.should be_true
        att.boundary.escalation_stripped.sort.should eq(%w[file.write fork])
        att.boundary.l3_unattended_denied_ok.should be_true
        att.boundary.l3_side_effects_executed.should eq(0)
        att.stages.total_ms.should be >= 0.0
        att.stages.dispatch_overhead_ms.should be >= 0.0
      end

      # 精确核验 6 成员下四路径终态与成员分布
      m6 = res.attempts.select(&.member_count.==(6))
      m6.find(&.outcome_path.==("success")).try do |att|
        att.observed_outcome.should eq("settled")
        att.done_members.should eq(6)
        att.failed_members.should eq(0)
      end
      m6.find(&.outcome_path.==("failure")).try do |att|
        att.observed_outcome.should eq("failed")
        att.done_members.should eq(0)
        att.failed_members.should eq(6)
      end
      m6.find(&.outcome_path.==("partial")).try do |att|
        att.observed_outcome.should eq("settled")
        att.done_members.should eq(3)
        att.failed_members.should eq(3)
      end
      m6.find(&.outcome_path.==("timeout")).try do |att|
        att.observed_outcome.should eq("expired")
        att.done_members.should eq(0)
        att.failed_members.should eq(6)
      end

      parsed = JSON.parse(res.to_json)
      parsed["summary"]["correctness_passed"].as_bool.should be_true
      parsed["measurement"]["clock_domain"].as_s.should eq("monotonic_single_process")
    end
  end

  it "负向篡改门槛：重复 join.report、跨会话回写串扰与 L3 成员重复均判 correctness_passed=false" do
    with_fj_temp_dir("tamper-dup-join") do |work_root|
      cfg = Sebas::Bench::ForkJoin::ForkJoinConfig.new(
        run_id: "spec-fj-tamper",
        member_counts: [2],
        outcome_paths: %w[success],
        rounds_per_case: 1
      )
      res = Sebas::Bench::ForkJoin::Harness.new.run(
        cfg, work_root,
        ->(_m : Int32, _p : String, _r : Int32, store : Sebas::Platform::Store::Store, parent_session : String, fork_id : String) {
          forged = %({"type":"join.report","fork_id":#{fork_id.to_json},"mode":"all","outcome":"settled","members":[]})
          store.append_transcript(parent_session, "system", forged)
          nil
        }
      )
      res.correctness_passed.should be_false
      res.attempts.first.l1_join_report_count.should eq(2)
      res.failures.map(&.code).should contain("duplicate_join_report")
    end

    # 负向 2：向非预期外部会话写入 transcript（§6 跨会话回写必判失败）
    with_fj_temp_dir("tamper-cross-session") do |work_root|
      cfg = Sebas::Bench::ForkJoin::ForkJoinConfig.new(
        run_id: "spec-fj-xtalk",
        member_counts: [2],
        outcome_paths: %w[success],
        rounds_per_case: 1
      )
      res = Sebas::Bench::ForkJoin::Harness.new.run(
        cfg, work_root,
        ->(_m : Int32, _p : String, _r : Int32, store : Sebas::Platform::Store::Store, _parent_session : String, _fork_id : String) {
          store.append_transcript("agent:other:acc:local:foreign-session", "system", "stray cross-session writeback")
          nil
        }
      )
      res.correctness_passed.should be_false
      res.attempts.first.cross_session_violations.should eq(1)
      res.attempts.first.member_sessions_valid.should be_false
      res.failures.map(&.code).should contain("cross_session_writeback")
    end

    # 负向 3：篡改 L1 join.report 中成员三元组，重复第 1 个成员 task_id 遗漏第 2 个成员
    with_fj_temp_dir("tamper-l3-dup-member") do |work_root|
      cfg = Sebas::Bench::ForkJoin::ForkJoinConfig.new(
        run_id: "spec-fj-l3dup",
        member_counts: [2],
        outcome_paths: %w[success],
        rounds_per_case: 1
      )
      res = Sebas::Bench::ForkJoin::Harness.new.run(
        cfg, work_root,
        ->(_m : Int32, _p : String, _r : Int32, store : Sebas::Platform::Store::Store, parent_session : String, fork_id : String) {
          m1_key = Sebas::Agents.session_key("bench", "internal", "fork", "#{fork_id}:1")
          dup_member = {"task_id" => "#{fork_id}:1", "session" => m1_key, "state" => "done", "lines" => 2}
          forged = {"type" => "join.report", "fork_id" => fork_id, "mode" => "all", "outcome" => "settled", "members" => [dup_member, dup_member]}.to_json
          store.db.exec("UPDATE transcripts SET content = ? WHERE id = (SELECT MAX(id) FROM transcripts WHERE session_key = ?)", forged, parent_session)
          nil
        }
      )
      res.correctness_passed.should be_false
      res.attempts.first.l3_index_triples_valid.should be_false
      res.failures.map(&.code).should contain("l3_index_triples_invalid")
    end
  end

  it "配置校验拒绝路径穿越 run_id、重复成员数、单成员 partial 与非法路径名" do
    expect_raises(ArgumentError, /run_id/) do
      Sebas::Bench::ForkJoin::ForkJoinConfig.new(run_id: "../bad").validate!
    end
    expect_raises(ArgumentError, /不得重复/) do
      Sebas::Bench::ForkJoin::ForkJoinConfig.new(run_id: "dup-m", member_counts: [1, 3, 3]).validate!
    end
    expect_raises(ArgumentError, /partial/) do
      Sebas::Bench::ForkJoin::ForkJoinConfig.new(run_id: "m1-partial", member_counts: [1], outcome_paths: %w[partial]).validate!
    end
    expect_raises(ArgumentError, /outcome_paths/) do
      Sebas::Bench::ForkJoin::ForkJoinConfig.new(run_id: "bad-p", outcome_paths: %w[success bogus]).validate!
    end
  end
end
