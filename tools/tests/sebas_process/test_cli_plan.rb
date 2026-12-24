# frozen_string_literal: true

# 只读多候选视图 plan（M4x-Parallel-WP1，#218）：与 next 同快照同策略，
# 返回全部就绪候选与带枚举码的排除集；首选与 next 恒等。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

require "socket"

class PlanCommandTest < Minitest::Test
  include SnapshotHelpers
  include CliHelpers

  def run_cli(argv)
    out = StringIO.new
    err = StringIO.new
    status = SebasAgents::CLI.new(out: out, err: err).run(argv)
    [status, out.string, err.string]
  end

  def test_single_candidate_is_selected_and_identical_to_next
    data = snapshot(issues: [issue(1, body: automation(order: [4, 1]))])
    view = plan(data)
    assert_equal 1, view.ready.size
    assert_equal 1, view.next_issue
    assert_equal "claim_issue", view.next_action
    assert_nil view.invalid_reason
  end

  def test_multiple_candidates_ordered_and_first_identical_to_next
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 2])),
      issue(2, body: automation(order: [4, 1])),
      issue(3, body: automation(order: [4, 3]))
    ])
    view = plan(data)
    assert_equal [2, 1, 3], view.ready.map(&:number)
    assert_equal "claim_issue", view.next_action
    # 首选恒等：next 选出的 issue 必须等于 plan.candidates[0]
    assert_equal select(data).issue, view.ready.first.number
    assert_equal view.next_issue, view.ready.first.number
  end

  def test_dependency_unmet_excluded_with_enum_code
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1], depends_on: [2], prose: "#2"), blocked_by: [2]),
      issue(2, body: automation(order: [4, 2]))
    ])
    view = plan(data)
    # 依赖卡 #2 本身就绪；被阻塞的只有声明前置的 #1
    assert_equal [2], view.ready.map(&:number)
    row = view.excluded.find { |entry| entry["issue"] == 1 }
    refute_nil row
    assert_equal "depends_on_unmet", row["code"]
    assert_includes row["reason"], "前置 #2"
    assert_equal "claim_issue", view.next_action
    assert_equal 2, view.next_issue
  end

  def test_open_pr_excluded_with_has_pr_code
    pr = {
      "number" => 50, "head_ref_name" => "feat/1", "state" => "OPEN",
      "merge_state_status" => "CLEAN", "checks" => [],
      "closing_issues" => [1], "review_threads" => []
    }
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1])),
      issue(2, body: automation(order: [4, 2]))
    ], pull_requests: [pr])
    view = plan(data)
    row = view.excluded.find { |entry| entry["issue"] == 1 }
    refute_nil row
    assert_equal "has_pr", row["code"]
    # 无 PR 关联的卡照常进入候选
    assert_equal [2], view.ready.map(&:number)
  end

  # Q9：needs:human 只作用于本卡。没有其他就绪卡时 plan 报 blocked（不是全局
  # needs_human），暂停卡以枚举码 needs_human 出现在 excluded 里。
  def test_needs_human_card_excluded_with_enum_code
    data = snapshot(issues: [issue(1, body: automation(order: [4, 1]), labels: ["needs:human"])])
    view = plan(data)
    assert_equal [], view.ready
    assert_equal "blocked", view.next_action
    row = view.excluded.find { |entry| entry["issue"] == 1 }
    refute_nil row
    assert_equal "needs_human", row["code"]
  end

  def test_claimed_card_reported_as_already_in_progress
    data = snapshot(issues: [issue(1, body: automation(order: [4, 1]), status: "In progress")])
    view = plan(data, record: {"issue" => 1, "phase" => "claimed", "worktree" => "../w"})
    assert_equal [], view.ready
    assert_equal "resume_issue", view.next_action
    assert_equal "already_in_progress", view.excluded.first["code"]
  end

  # 主线仍不可执行但「还有工作卡」时（这里是一张被 needs:human 挡住的卡），
  # 才轮到并行轨补位；主线只剩非工作卡时应走 handoff_release（见下一条）。
  def test_parallel_fallback_candidates_identical_to_next
    data = snapshot(
      issues: [
        issue(1, labels: ["needs:human"], body: automation(order: [4, 1])),
        issue(9, milestone: 1, body: automation(order: [4, 1]))
      ],
      milestones: [
        milestone(number: 2, order: "4", track: "main", open_issues: 1),
        milestone(number: 1, order: "4x", track: "parallel", open_issues: 1)
      ]
    )
    view = plan(data)
    action = select(data)
    assert_equal "claim_issue", action.action
    assert_equal action.issue, view.next_issue
    assert_equal [action.issue], view.ready.map(&:number)
    assert_equal 1, view.milestone
  end

  def test_all_blocked_keeps_main_excluded_and_reports_blocked
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], depends_on: [2], prose: "#2"), blocked_by: [2]),
        issue(2, body: automation(order: [4, 2], depends_on: [3], prose: "#3"), blocked_by: [3]),
        # not_planned 不算完成（§2.3）：作为 #2 的前置，阻塞而不判非法
        issue(3, body: automation(order: [4, 3]), state: "CLOSED", state_reason: "not_planned")
      ]
    )
    view = plan(data)
    assert_equal "blocked", view.next_action
    assert_equal [], view.ready
    assert_equal [1, 2], view.excluded.map { |entry| entry["issue"] }
    assert view.excluded.all? { |entry| entry["code"] == "depends_on_unmet" }
  end

  def test_invalid_graph_reported_as_invalid_plan
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1])),
      issue(2, body: automation(order: [4, 1]))
    ])
    view = plan(data)
    assert_equal "invalid_plan", view.next_action
    assert_includes view.invalid_reason, "计划顺序"
  end

  # 验收背压口径（#221 §4）：只数待核验的 merge_ready，不是 open PR 数。
  def test_verifier_queue_depth_counts_only_merge_ready
    mq = SebasAgents::MergeQueue
    leases = [
      SebasAgents::Policy::Routing::LeaseAction.new(issue: 1, action: "merge_ready", reason: "x", pr: 10),
      SebasAgents::Policy::Routing::LeaseAction.new(issue: 2, action: "merge_ready", reason: "x", pr: 11),
      SebasAgents::Policy::Routing::LeaseAction.new(issue: 3, action: "wait", reason: "y", pr: 12),
      SebasAgents::Policy::Routing::LeaseAction.new(issue: 4, action: "needs_human", reason: "z", pr: nil),
      SebasAgents::Policy::Routing::LeaseAction.new(issue: 5, action: "resume_pr", reason: "w", pr: 13)
    ]
    assert_equal 2, mq.verifier_queue_depth(leases), "只有 merge_ready 且带 PR 的才算待验收"
  end

  # CLI 级：离线快照 + JSON 契约字段 + 退出码。
  def test_cli_plan_emits_contract_payload
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 2])),
      issue(2, body: automation(order: [4, 1]))
    ], pull_requests: [
      {"number" => 50, "head_ref_name" => "feat/9", "state" => "OPEN",
       "merge_state_status" => "CLEAN", "checks" => [],
       "closing_issues" => [9], "review_threads" => []}
    ])
    Dir.mktmpdir do |dir|
      snap = File.join(dir, "s.json")
      File.write(snap, JSON.generate(data), encoding: "UTF-8")
      status, out, = run_cli(["plan", "--snapshot", snap])
      assert_equal 0, status
      payload = JSON.parse(out)
      assert_equal true, payload["ok"]
      assert_equal 1, payload["capacity"]
      # 该 PR 的卡 #9 不在快照里，队列没有 merge_ready 租约 → 背压为 0。
      # 口径是「待独立核验的 merge_ready 数」，不是 open PR 数。
      assert_equal 0, payload["verifier_queue_depth"]
      assert_equal "claim_issue", payload["next_action"]
      assert_equal 2, payload["next_issue"]
      assert_equal [2, 1], payload["candidates"].map { |c| c["issue"] }
      assert_equal true, payload["candidates"].first["selected"]
      refute payload["candidates"].last["selected"]
      assert_nil payload["candidates"].first["scope_conflict"]
      assert_equal "deadbeef", payload["observed_main"]
      assert payload["excluded"].all? { |row| row.key?("reason") && row.key?("detail") }
    end
  end

  # 容量配置（recovery §5 / Q3）：快照 capacity 贯穿到 plan 输出，
  # capacity_used 为在途卡数；异机在途卡不再把整个视图打成 wait。
  def test_cli_plan_emits_capacity_fields_from_snapshot
    # Q4=A 强制：容量 >1 时两卡都要声明 scope 且不重叠，否则缺 scope 独占容量。
    data = snapshot(issues: [
      issue(1, body: automation(scope: ["src/store/"]), status: "In progress"),
      issue(2, body: automation(order: [4, 2], scope: ["src/keys/"]))
    ], capacity: 2)
    Dir.mktmpdir do |dir|
      snap = File.join(dir, "s.json")
      File.write(snap, JSON.generate(data), encoding: "UTF-8")
      status, out, = run_cli(["plan", "--snapshot", snap])
      assert_equal 0, status
      payload = JSON.parse(out)
      assert_equal 2, payload["capacity"]
      assert_equal 2, payload["capacity_limit"]
      assert_operator payload["capacity_used"], :<=, payload["capacity_limit"]
      assert_equal 1, payload["capacity_used"]
      assert_equal "claim_issue", payload["next_action"]
    end
  end

  # 迁移期容量恒 1（Q10=B）：v1 遗留记录仍活动时有效容量钳回 1；
  # released 遗留不构成约束。钳制只影响判定输出，不改快照文件。
  def test_plan_capacity_clamped_during_migration_window
    data = snapshot(issues: [issue(1, body: automation)], capacity: 2)
    Dir.mktmpdir do |dir|
      snap = File.join(dir, "s.json")
      File.write(snap, JSON.generate(data), encoding: "UTF-8")
      sebas_dir = File.join(dir, ".sebas-agent")
      Dir.mkdir(sebas_dir)
      legacy = File.join(sebas_dir, "run.json")

      File.write(legacy, JSON.generate({"issue" => 9, "phase" => "claimed", "schema" => 1}), encoding: "UTF-8")
      Dir.chdir(dir) do
        status, out, = run_cli(["plan", "--snapshot", snap])
        assert_equal 0, status
        assert_equal 1, JSON.parse(out)["capacity"]
      end

      File.write(legacy, JSON.generate({"issue" => 9, "phase" => "released", "schema" => 1}), encoding: "UTF-8")
      Dir.chdir(dir) do
        status, out, = run_cli(["plan", "--snapshot", snap])
        assert_equal 0, status
        assert_equal 2, JSON.parse(out)["capacity"]
      end
    end
  end

  def test_cli_plan_invalid_plan_exits_refused
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1])),
      issue(2, body: automation(order: [4, 1]))
    ])
    Dir.mktmpdir do |dir|
      snap = File.join(dir, "s.json")
      File.write(snap, JSON.generate(data), encoding: "UTF-8")
      status, out, = run_cli(["plan", "--snapshot", snap])
      assert_equal 1, status
      payload = JSON.parse(out)
      assert_equal false, payload["ok"]
      assert_equal "invalid_plan", payload["next_action"]
      assert_includes payload["invalid_reason"], "计划顺序"
    end
  end

  # ---- 派发模式：在途动作不清空剩余容量的新卡候选 ----

  def pr_fixture(number, issue:, state: "OPEN", merge_state_status: "BLOCKED", checks: [], files: nil)
    {
      "number" => number, "head_ref_name" => "feat/#{issue}", "base_ref_name" => "main",
      "state" => state, "merge_state_status" => merge_state_status, "checks" => checks,
      "closing_issues" => [issue], "review_threads" => [],
      "files" => files || [{"filename" => "src/a/x.cr"}]
    }
  end

  def pending_check
    [{"name" => "spec / ubuntu-latest", "status" => "IN_PROGRESS", "conclusion" => nil}]
  end

  # 验收 2：release_ready 清理已合并租约时，同轮仍给出下一批可认领候选；
  # 另一张等 CI 的租约继续保留在 leases 里。
  def test_release_ready_keeps_candidates_and_other_leases
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), state: "CLOSED", state_reason: "COMPLETED"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"])),
        issue(3, body: automation(order: [4, 3], scope: ["src/c/"]), status: "In progress")
      ],
      pull_requests: [
        pr_fixture(50, issue: 1, state: "MERGED", files: [{"filename" => "src/a/x.cr"}]),
        pr_fixture(51, issue: 3, checks: pending_check, files: [{"filename" => "src/c/x.cr"}])
      ],
      capacity: 2
    )
    view = plan(data, records: [
      {"issue" => 1, "pr" => 50, "phase" => "claimed"},
      {"issue" => 3, "pr" => 51, "phase" => "claimed"}
    ])
    assert_equal "release_ready", view.next_action
    assert_equal 1, view.next_issue
    assert_equal [2], view.ready.map(&:number)
    lease = view.leases.find { |item| item.issue == 3 }
    refute_nil lease
    assert_equal "wait", lease.action
  end

  # 验收 1：一张卡等 CI（租约保留），另一张新卡在剩余容量内可派发。
  def test_waiting_lease_does_not_block_new_candidate
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, checks: pending_check)],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "claim_issue", view.next_action
    assert_equal 2, view.next_issue
    assert_equal [2], view.ready.map(&:number)
    assert_equal "wait", view.leases.find { |item| item.issue == 1 }.action
  end

  def test_resume_issue_with_remaining_capacity_exposes_new_candidate
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "phase" => "claimed"})
    assert_equal "resume_issue", view.next_action
    assert_equal 1, view.next_issue
    assert_equal [2], view.ready.map(&:number)
  end

  def test_resume_pr_with_remaining_capacity_exposes_new_candidate
    failing = [{"name" => "spec / ubuntu-latest", "status" => "COMPLETED", "conclusion" => "FAILURE"}]
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, checks: failing)],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "resume_pr", view.next_action
    assert_equal [2], view.ready.map(&:number)
  end

  def test_merge_ready_with_remaining_capacity_exposes_new_candidate
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, merge_state_status: "CLEAN")],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "merge_ready", view.next_action
    assert_equal [2], view.ready.map(&:number)
    assert_equal 1, view.leases.count { |item| item.action == "merge_ready" }
  end

  # 验收 3：在途动作存在时，scope 重叠的候选仍被排除（只能单开）。
  def test_lease_action_still_filters_overlapping_scope_candidate
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/a/store/"]))
      ],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "phase" => "claimed"})
    assert_equal "resume_issue", view.next_action
    assert_equal [], view.ready
    row = view.excluded.find { |entry| entry["issue"] == 2 }
    refute_nil row
    assert_equal "scope_conflict", row["code"]
  end

  # 容量已满（wait）没有剩余槽位：不给出无法 claim 的候选。
  def test_capacity_full_wait_exposes_no_candidates
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, checks: pending_check)],
      capacity: 1
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "wait", view.next_action
    assert_equal [], view.ready
  end

  # invalid_plan 仍是全局停止：在途租约非法时，即使有就绪新卡也不返回候选。
  def test_invalid_lease_action_stops_candidates_globally
    bad_pr = pr_fixture(50, issue: 1).merge("base_ref_name" => "develop")
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [bad_pr],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "invalid_plan", view.next_action
    assert_equal [], view.ready
    assert_includes view.invalid_reason, "目标分支"
  end

  # 里程碑评估出的 invalid_plan 覆盖在途动作（全局停止，不返回候选）。
  def test_invalid_milestone_overrides_pending_lease_action
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"])),
        issue(3, body: automation(order: [4, 2], scope: ["src/c/"]))
      ],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "phase" => "claimed"})
    assert_equal "invalid_plan", view.next_action
    assert_equal [], view.ready
    assert_includes view.invalid_reason, "计划顺序"
  end

  # 在途动作存在且主线 blocked 时，并行轨候选仍可补位。
  def test_pending_lease_action_exposes_parallel_track_candidate
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, labels: ["needs:human"], body: automation(order: [4, 2])),
        issue(9, milestone: 1, body: automation(order: [4, 1], scope: ["src/b/"]))
      ],
      milestones: [
        milestone(number: 2, order: "4", track: "main", open_issues: 2),
        milestone(number: 1, order: "4x", track: "parallel", open_issues: 1)
      ],
      capacity: 2
    )
    view = plan(data, record: {"issue" => 1, "phase" => "claimed"})
    assert_equal "resume_issue", view.next_action
    assert_equal [9], view.ready.map(&:number)
  end

  # settled 记录（PR 已合并、issue 仍 open In progress）不占容量：容量 1 仍可给出候选。
  def test_settled_open_record_does_not_consume_capacity
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), status: "In progress"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, state: "MERGED")],
      capacity: 1
    )
    view = plan(data, record: {"issue" => 1, "pr" => 50, "phase" => "claimed"})
    assert_equal "release_ready", view.next_action
    assert_equal [2], view.ready.map(&:number)
  end

  # CLI 级：--record / runs 记录走同一派发逻辑，release_ready 的 payload 带 candidates。
  def test_cli_plan_release_ready_payload_includes_candidates
    data = snapshot(
      issues: [
        issue(1, body: automation(order: [4, 1], scope: ["src/a/"]), state: "CLOSED", state_reason: "COMPLETED"),
        issue(2, body: automation(order: [4, 2], scope: ["src/b/"]))
      ],
      pull_requests: [pr_fixture(50, issue: 1, state: "MERGED")],
      capacity: 2
    )
    Dir.mktmpdir do |dir|
      snap = File.join(dir, "s.json")
      File.write(snap, JSON.generate(data), encoding: "UTF-8")
      runs = File.join(dir, ".sebas-agent", "runs")
      FileUtils.mkdir_p(runs)
      record = {
        "issue" => 1, "branch" => "feat/1", "phase" => "claimed", "pr" => 50,
        "coordinator_id" => "ShiningRay", "host" => Socket.gethostname,
        "pid" => 999_999, "last_heartbeat_at" => "2020-01-01T00:00:00Z", "schema" => 2
      }
      File.write(File.join(runs, "1.json"), JSON.generate(record), encoding: "UTF-8")
      Dir.chdir(dir) do
        status, out, = run_cli(["plan", "--snapshot", snap])
        assert_equal 0, status
        payload = JSON.parse(out)
        assert_equal "release_ready", payload["next_action"]
        assert_equal [2], payload["candidates"].map { |item| item["issue"] }
        assert_equal true, payload["candidates"].first["selected"]
      end
    end
  end

end
