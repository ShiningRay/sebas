# frozen_string_literal: true

# 合并队列规划（M4x-Parallel-WP3，#221；Proposal §7.2）。
#
# 队列只做确定性规划：给定逐租约动作表与快照，算出队首 PR 在链上的下一步。
# 不发任何写——执行仍是 coordinator 逐条跑命令。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class MergeQueueTest < Minitest::Test
  include SnapshotHelpers

  def pr(number:, issue:, state: "OPEN", merge_state: "CLEAN", checks: [], threads: [],
    base: "main", head: "sha#{number}", body: nil, merged: false, files: nil,
    merge_commit: nil)
    {
      "number" => number,
      "head_ref_name" => "feat/#{issue}",
      "base_ref_name" => base,
      "head_sha" => head,
      "state" => state,
      "merged" => merged,
      "merge_state_status" => merge_state,
      # 同一 head/context 在 GitHub 只有一条结果；按 name 覆盖，不能同时给
      # SKIPPED 与 SUCCESS 两份同名记录，否则测试会把「旧记录被取代」误写成通过。
      "checks" => SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
        checks.find { |check| check["name"] == name } ||
          {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      end + checks.reject { |check| SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.include?(check["name"]) },
      "closing_issues" => [issue],
      "review_threads" => threads,
      "body" => body,
      "files" => files,
      "merge_commit" => merge_commit
    }
  end

  def lease(issue:, pr:, action: "merge_ready", owned: true)
    SebasAgents::Policy::Selection::LeaseAction.new(
      issue: issue, action: action, reason: "t", pr: pr, owned: owned)
  end

  def snap_with(prs)
    SebasAgents::Model::Snapshot.from_hash(snapshot(issues: [], pull_requests: prs))
  end

  # 默认把所有 PR 的当前 head 视为「已核验」：本文件的用例大多在测链上其他
  # 环节，不该每条都重述核验绑定。需要测核验绑定的用例显式传 verified_heads。
  def plan(leases, prs, verified_heads: nil)
    heads = verified_heads || prs.to_h { |item| [item["number"], item["head_sha"]] }
      .then { |by_pr| leases.to_h { |item| [item.issue, by_pr[item.pr]] } }
    SebasAgents::MergeQueue.plan(leases, snap_with(prs), verified_heads: heads)
  end

  # CHANGELOG.md 变更的 fixture：REST /pulls/N/files 的形状（filename + patch）。
  # 带 hunk 头与一行上下文，证明它们不会被当成增行参与核验。
  def changelog_file(*added)
    patch = "@@ -1,3 +1,5 @@\n## [Unreleased]\n" + added.map { |line| "+#{line}" }.join("\n")
    [{"filename" => "CHANGELOG.md", "patch" => patch}]
  end

  # --- 链上步骤 ---

  def test_empty_queue
    queue = plan([], [])
    assert queue.empty?
    assert_nil queue.head
  end

  def test_clean_pr_goes_straight_to_merge
    prs = [pr(number: 50, issue: 1)]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal 1, queue.head
    assert_equal "merge", queue.step
    assert_includes queue.blocked_by, "--match-head-commit sha50"
  end

  def test_only_merge_ready_leases_enter_queue
    prs = [pr(number: 50, issue: 1), pr(number: 51, issue: 2)]
    queue = plan([
      lease(issue: 1, pr: 50, action: "resume_pr"),
      lease(issue: 2, pr: 51)
    ], prs)
    assert_equal [2], queue.entries.map { |entry| entry.issue }
  end

  def test_failed_checks_block_at_verify
    prs = [pr(number: 50, issue: 1,
      checks: [{"name" => "spec / ubuntu-latest", "status" => "COMPLETED", "conclusion" => "FAILURE"}])]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "失败检查"
  end

  def test_pending_checks_block_at_verify
    prs = [pr(number: 50, issue: 1,
      checks: [{"name" => "spec / ubuntu-latest", "status" => "IN_PROGRESS", "conclusion" => nil}])]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "未完成的检查"
  end

  def test_skipped_required_checks_block_before_merge_state
    prs = [pr(number: 50, issue: 1, merge_state: "BLOCKED",
      checks: [{"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SKIPPED"}])]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "必检被跳过"
  end

  def test_missing_required_checks_block_before_merge_state
    checks = SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.reject { |name| name == "verify" }
      .map { |name| {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"} }
    prs = [pr(number: 50, issue: 1, merge_state: "CLEAN")]
    prs.first["checks"] = checks
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "必检未实际成功：verify"
  end

  def test_unstable_from_advisory_does_not_block_merge_queue
    checks = [
      {"name" => "CodeRabbit", "status" => "COMPLETED", "conclusion" => "CANCELLED"},
      {"name" => "docs", "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    ]
    prs = [pr(number: 50, issue: 1, merge_state: "UNSTABLE", checks: checks)]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "merge", queue.step
  end

  def test_behind_pr_updates_before_assessing_stale_required_results
    skipped = {"name" => "ameba", "status" => "COMPLETED", "conclusion" => "SKIPPED"}
    prs = [pr(number: 50, issue: 1, merge_state: "BEHIND", checks: [skipped])]
    prs.first["checks"].reject! { |check| check["name"] == "verify" }
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "update_branch", queue.step
    assert_includes queue.blocked_by, "重跑 verify merge --pre"
  end

  def test_unresolved_threads_block_at_verify
    prs = [pr(number: 50, issue: 1, threads: [{"isResolved" => false}])]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "review thread"
  end

  def test_wrong_base_blocks_at_verify
    prs = [pr(number: 50, issue: 1, base: "release/0.2")]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "只允许 main"
  end

  def test_closed_not_merged_needs_human_decision
    prs = [pr(number: 50, issue: 1, state: "CLOSED")]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "verify_pre", queue.step
    assert_includes queue.blocked_by, "人工裁决"
  end

  def test_merged_pr_releases_after_main_checks_confirmed
    prs = [pr(number: 50, issue: 1, state: "MERGED", merged: true)]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "release", queue.step
    assert_includes queue.blocked_by, "unclaim"
  end

  # --- CHANGELOG 核验（#309 方案 A：worker 携带、队列只读核验）---

  def marker_body(*entries)
    "#{SebasAgents::MergeQueue::CHANGELOG_MARKER}\n```\n#{entries.join("\n")}\n```\n"
  end

  # 验收用例 1·核验通过：marker 条目以 diff 增行出现在 PR 的 CHANGELOG.md
  # 变更里 → 直接落到 merge。hunk 头与上下文行不参与比对。
  def test_changelog_verified_lets_queue_merge
    prs = [pr(number: 50, issue: 1, body: marker_body("- **新功能**（M5）：说明 (#50)"),
      files: changelog_file("- **新功能**（M5）：说明 (#50)"))]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "merge", queue.step
  end

  # 验收用例 2·条目缺失：PR 改了 CHANGELOG.md 但 diff 里没有本 PR 的引用行。
  def test_missing_changelog_entry_blocks_merge
    prs = [pr(number: 50, issue: 1, body: marker_body("- **条目一** (#50)", "- **条目二** (#50)"),
      files: changelog_file("- 别的条目 (#49)"))]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "changelog", queue.step
    assert_includes queue.blocked_by, "缺少"
    assert_equal 2, queue.entries.first.changelog_pending.length
  end

  # 完全没带 CHANGELOG.md 变更也算缺失：条目不会随合并进入 main。
  def test_pr_without_changelog_change_blocks_merge
    prs = [pr(number: 50, issue: 1, body: marker_body("- 条目 (#50)"),
      files: [{"filename" => "src/bus/x.cr", "patch" => "@@ -1 +1,2 @@\n+code"}])]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "changelog", queue.step
    assert_includes queue.blocked_by, "未携带"
  end

  # 验收用例 3·文本不一致：diff 里有本 PR 的引用行，但文本与声明不同。
  def test_inconsistent_changelog_entry_blocks_merge
    prs = [pr(number: 50, issue: 1, body: marker_body("- **新功能**：说明 (#50)"),
      files: changelog_file("- **新功能**：另一套说明 (#50)"))]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "changelog", queue.step
    assert_includes queue.blocked_by, "不一致"
  end

  # 验收用例 4·全角括号归一化：marker 半角、diff 全角（或反之）按同一条目算。
  def test_fullwidth_parens_normalize_to_halfwidth
    prs = [pr(number: 50, issue: 1, body: marker_body("- **条目**（#50）"),
      files: changelog_file("- **条目** (#50)"))]
    assert_equal "merge", plan([lease(issue: 1, pr: 50)], prs).step

    mirrored = [pr(number: 50, issue: 1, body: marker_body("- **条目** (#50)"),
      files: changelog_file("- **条目**（#50）"))]
    assert_equal "merge", plan([lease(issue: 1, pr: 50)], mirrored).step
  end

  # 验收用例 5·无 marker 块：不声明条目就不核验，直接放行（流程文档改为
  # 「每张 PR 都携带」，但队列只对声明了的 PR 把关——漏声明靠 review 拦）。
  def test_pr_without_marker_needs_no_verification
    prs = [pr(number: 50, issue: 1, body: "普通正文，无 marker", files: changelog_file("- 条目 (#49)"))]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "merge", queue.step
    assert_nil queue.entries.first.changelog_pending
  end

  # 声明了 marker 但条目为空：仍卡住，空块不能当作「已完成」静默放行。
  def test_empty_changelog_block_still_pending
    body = "#{SebasAgents::MergeQueue::CHANGELOG_MARKER}\n```\n```\n"
    prs = [pr(number: 50, issue: 1, body: body, files: changelog_file("- 条目 (#50)"))]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "changelog", queue.step
    assert_equal [], queue.entries.first.changelog_pending
    assert_includes queue.blocked_by, "空块"
  end

  # files 未取回（快照缺详情）按不可判定处理，不得当通过。
  def test_unfetched_files_fail_closed
    body = marker_body("- 条目 (#50)")
    prs = [pr(number: 50, issue: 1, body: body)]
    queue = plan([lease(issue: 1, pr: 50)], prs)
    assert_equal "changelog", queue.step
    assert_includes queue.blocked_by, "未取回"
  end

  # 其它文件的变更不影响核验：CHANGELOG 增行存在即通过。
  def test_other_files_do_not_disturb_verification
    body = marker_body("- 条目 (#50)")
    files = [{"filename" => "src/bus/x.cr", "patch" => "@@ -1 +1,2 @@\n+code"}] +
      changelog_file("- 条目 (#50)")
    prs = [pr(number: 50, issue: 1, body: body, files: files)]
    assert_equal "merge", plan([lease(issue: 1, pr: 50)], prs).step
  end

  # --- 串行：队首按 issue 号稳定排序，一次只处理一张 ---

  def test_queue_is_serial_and_stable
    prs = [pr(number: 52, issue: 3), pr(number: 50, issue: 1), pr(number: 51, issue: 2)]
    leases = [lease(issue: 3, pr: 52), lease(issue: 1, pr: 50), lease(issue: 2, pr: 51)]
    queue = plan(leases, prs)
    assert_equal [1, 2, 3], queue.entries.map { |entry| entry.issue }
    assert_equal 1, queue.head
    # 与输入顺序无关：同样的集合再规划一次结果相同
    assert_equal queue.entries.map(&:issue), plan(leases.reverse, prs).entries.map(&:issue)
  end

  # --- 串行点：main 必需检查（#326，Evidence 退场后的新串行单位）---

  def plan_with_checks(leases, prs, pending_main_checks:)
    heads = prs.to_h { |item| [item["number"], item["head_sha"]] }
      .then { |by_pr| leases.to_h { |item| [item.issue, by_pr[item.pr]] } }
    SebasAgents::MergeQueue.plan(leases, snap_with(prs),
      pending_main_checks: pending_main_checks, verified_heads: heads)
  end

  def test_pending_main_checks_block_whole_queue
    prs = [pr(number: 50, issue: 1, state: "MERGED", merged: true),
           pr(number: 51, issue: 2)]
    queue = plan_with_checks([lease(issue: 1, pr: 50), lease(issue: 2, pr: 51)], prs,
      pending_main_checks: [{issue: 1, pr: 50, merge_commit: "abc123", state: "pending",
                             reason: "#1 的 merge commit abc123：等待 main 必检完成：ameba"}])
    assert_equal [], queue.entries.map(&:issue)
    assert_equal 1, queue.head
    assert_equal "main_checks", queue.step
    assert_includes queue.blocked_by, "merge commit abc123"
  end

  def test_main_checks_block_reason_defaults
    prs = []
    queue = plan_with_checks([], prs,
      pending_main_checks: [{issue: 7, pr: 60, state: "unfetched"}])
    assert_equal "main_checks", queue.step
    assert_equal 7, queue.head
    assert_includes queue.blocked_by, "main 必需检查未全绿"
  end

  def test_cleared_main_checks_let_queue_merge
    prs = [pr(number: 50, issue: 1)]
    queue = plan_with_checks([lease(issue: 1, pr: 50)], prs, pending_main_checks: [])
    assert_equal "merge", queue.step
  end

  def test_steps_chain_has_main_checks_in_order
    assert_equal %w[update_branch verify_pre changelog merge main_checks release],
      SebasAgents::MergeQueue::STEPS
  end
end
