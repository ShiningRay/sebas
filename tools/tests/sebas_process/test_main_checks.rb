# frozen_string_literal: true

# main 必需检查等待器（#313 / WP #326）：Evidence 串行点退场后的纯判定单元。
#
# 覆盖验收要求的确定行为：成功、失败、取消、超时、必检上下文缺失、
# 形状非法数据与 sha 无法匹配。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class MainChecksTest < Minitest::Test
  REQUIRED = ["spec / ubuntu-latest", "ameba", "verify"].freeze
  NOW = Time.iso8601("2026-11-29T12:00:00Z")

  def run_check(required: REQUIRED, runs: nil, statuses: [], merged_at: nil,
    now: NOW, timeout: SebasAgents::MainChecks::TIMEOUT_SECONDS)
    runs ||= REQUIRED.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end
    SebasAgents::MainChecks.evaluate(
      required: required,
      check_runs: {"check_runs" => runs},
      statuses: {"statuses" => statuses},
      merged_at: merged_at, now: now, timeout: timeout
    )
  end

  # 全部必检成功 → green。
  def test_green_when_all_required_success
    assert run_check.green?
  end

  # commit status 形态（state=success，无 status/conclusion）同样算成功。
  def test_status_context_success_by_state
    result = run_check(runs: [], statuses: REQUIRED.map do |name|
      {"name" => name, "state" => "success"}
    end)
    assert result.green?
  end

  # 失败 / 取消 / 超时结论都是 failed：停队，不得直接合下一张。
  def test_failed_cancelled_and_timed_out_are_failed
    %w[FAILURE CANCELLED TIMED_OUT ACTION_REQUIRED].each do |conclusion|
      result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => conclusion}])
      assert_equal "failed", result.state, conclusion
      assert_includes result.failed, "ameba"
      assert_includes result.reason, "不得直接合下一张"
    end
  end

  # commit status 的 state=failure 同样判 failed（statuses 无 conclusion 字段）。
  def test_status_context_failure_by_state
    result = run_check(runs: [], statuses: [{"name" => "ameba", "state" => "failure"}])
    assert_equal "failed", result.state
  end

  # 进行中 → pending；同 context 的 check run 优先于 status。
  def test_pending_check_run_wins_over_status
    result = run_check(runs: [{"name" => "ameba", "status" => "IN_PROGRESS", "conclusion" => nil}],
      statuses: [{"name" => "ameba", "state" => "success"}])
    assert_equal "pending", result.state
    assert_includes result.pending, "ameba"
    refute_includes result.missing, "ameba"
  end

  # 必检上下文缺失 → missing（未超时为 pending 等待，可观察）。
  def test_missing_required_context_is_pending_before_timeout
    result = run_check(runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}])
    assert_equal "pending", result.state
    assert_includes result.missing, "verify"
    assert_includes result.reason, "等待 main 必检完成"
  end

  # 超时（merged_at 距 now 超过窗口仍缺项）→ timeout，fail-closed 等人工。
  def test_missing_beyond_timeout_is_timeout
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: NOW - (SebasAgents::MainChecks::TIMEOUT_SECONDS + 60))
    assert_equal "timeout", result.state
    assert_includes result.reason, "人工"
  end

  # 窗口边界内不误判超时。
  def test_within_timeout_stays_pending
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: NOW - 60)
    assert_equal "pending", result.state
  end

  # merged_at 缺失或非法：不判超时（等待优于误判死锁），保持 pending。
  def test_unparseable_merged_at_never_times_out
    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: "not-a-timestamp")
    assert_equal "pending", result.state

    result = run_check(
      runs: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}],
      merged_at: nil)
    assert_equal "pending", result.state
  end

  # 必检清单为空（分支保护读取失败）→ failed：fail-closed，绝不放行。
  def test_empty_required_is_failed
    result = run_check(required: [])
    assert_equal "failed", result.state
    assert_includes result.reason, "分支保护"
  end

  # 数据形状非法（非对象、缺数组键、节点缺 name）按缺失处理，不产出假绿。
  def test_malformed_payloads_fail_closed
    result = SebasAgents::MainChecks.evaluate(
      required: REQUIRED, check_runs: "garbage", statuses: nil, merged_at: nil, now: NOW)
    assert_equal "pending", result.state
    assert_equal REQUIRED.sort, result.missing.sort

    result = SebasAgents::MainChecks.evaluate(
      required: REQUIRED,
      check_runs: {"check_runs" => [{"status" => "COMPLETED", "conclusion" => "SUCCESS"}]},
      statuses: {}, merged_at: nil, now: NOW)
    assert_equal "pending", result.state
  end

  # 非必检（advisory）的失败不进判定：等待器只认分支保护清单。
  def test_advisory_failure_does_not_disturb_verdict
    result = run_check(runs: REQUIRED.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end + [{"name" => "CodeRabbit", "status" => "COMPLETED", "conclusion" => "CANCELLED"}])
    assert result.green?
  end
end

class PendingMainChecksTest < Minitest::Test
  include SnapshotHelpers

  SHA = ("c" * 40).freeze

  # 假 gateway：可注入数据或失败。
  FakeFetch = Data.define(:payload, :error) do
    def fetch_commit_required_checks(_sha)
      raise error if error

      payload
    end
  end

  def merged_pr(number: 60, issue: 1, sha: SHA)
    {"number" => number, "state" => "MERGED", "merged" => true,
     "head_ref_name" => "feat/#{issue}", "base_ref_name" => "main",
     "head_sha" => "head#{number}", "merge_state_status" => "CLEAN",
     "checks" => [], "review_threads" => [],
     "closing_issues" => [issue], "foreign_issues" => [],
     "merge_commit" => sha}
  end

  def green_payload
    {"required" => ["ameba"],
     "check_runs" => {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SUCCESS"}]},
     "statuses" => {"statuses" => []}}
  end

  def record(issue: 1, pr: 60, sha: SHA, phase: "merging")
    {"issue" => issue, "pr" => pr, "phase" => phase, "merge_commit" => sha,
     "merged_at" => "2026-11-29T11:00:00Z"}
  end

  def cli_run(snap, records, gateway: nil)
    SebasAgents::CLI.new(out: StringIO.new, err: StringIO.new)
      .send(:pending_main_checks, snap, records, gateway: gateway)
  end

  def test_green_result_is_dropped
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_empty cli_run(snap, [record], gateway: FakeFetch.new(green_payload, nil))
  end

  # 非 green（失败）保留：队列按串行点阻塞。
  def test_failed_result_is_kept
    payload = {"required" => ["ameba"],
               "check_runs" => {"check_runs" => [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "FAILURE"}]},
               "statuses" => {"statuses" => []}}
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    entries = cli_run(snap, [record], gateway: FakeFetch.new(payload, nil))
    assert_equal 1, entries.length
    assert_equal "failed", entries.first[:state]
    assert_includes entries.first[:reason], "必检已失败"
  end

  # released 记录不入列：串行点已随释放解除。
  def test_released_record_is_ignored
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_empty cli_run(snap, [record(phase: "released")], gateway: FakeFetch.new(green_payload, nil))
  end

  # PR 未合并的记录不入列。
  def test_unmerged_record_is_ignored
    open_pr = merged_pr.merge("state" => "OPEN", "merged" => false)
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [open_pr]))
    assert_empty cli_run(snap, [record], gateway: FakeFetch.new(green_payload, nil))
  end

  # 记录与快照都缺 merge commit：unknown_commit 入列（fail-closed，不猜 sha）。
  def test_unknown_merge_commit_is_fail_closed
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr(sha: "")]))
    entries = cli_run(snap, [record(sha: "")], gateway: FakeFetch.new(green_payload, nil))
    assert_equal "unknown_commit", entries.first[:state]
    assert_includes entries.first[:reason], "无法匹配 merge commit"
  end

  # 记录缺 merge_commit 时回退读快照：快照有合法 sha 即照常判定。
  def test_snapshot_sha_used_when_record_sha_empty
    other = ("d" * 40)
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr(sha: other)]))
    entries = cli_run(snap, [record(sha: "")], gateway: FakeFetch.new(green_payload, nil))
    assert_empty entries
  end

  # 离线（gateway nil）：unfetched 入列，绝不假绿。
  def test_offline_snapshot_is_unfetched
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    entries = cli_run(snap, [record], gateway: nil)
    assert_equal "unfetched", entries.first[:state]
    assert_includes entries.first[:reason], "离线快照"
  end

  # 抓取异常向上冒泡：调用方（queue/plan）按 CommandError 拒绝本轮，不静默放行。
  def test_fetch_error_propagates
    snap = SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: [merged_pr]))
    assert_raises SebasAgents::CommandError do
      cli_run(snap, [record],
        gateway: FakeFetch.new(nil, SebasAgents::CommandError.new("branches API 失败", command: ["gh"])))
    end
  end
end
