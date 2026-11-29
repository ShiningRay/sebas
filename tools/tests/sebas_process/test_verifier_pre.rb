# frozen_string_literal: true

# Verifier 的合并前自检（--pre）：两阶段块、CI 读数、review thread 与伪造合并。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class VerifierPreTest < Minitest::Test
  include SnapshotHelpers

  def pre_data(issue_body:, pr_extra: {}, issue_state: "OPEN")
    snapshot(
      issues: [issue(39, body: issue_body, state: issue_state)],
      pull_requests: [{
        "number" => 10, "state" => "OPEN", "closing_issues" => [39],
        "checks" => SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
          {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
        end,
        "review_threads" => []
      }.merge(pr_extra)],
      trusted_bots: ["github-actions[bot]"],
      source_authors: {
        "https://github.com/o/r/issues/1#issuecomment-1" => "github-actions[bot]"
      },
      source_bodies: {
        "https://github.com/o/r/issues/1#issuecomment-1" => evidence(
          subject: "issue:39", merged: false, source: "workflow"
        )
      }
    )
  end

  def run_pre(data)
    SebasAgents::Verifier.verify_merge(
      10, 39, SebasAgents::Model::Snapshot.from_hash(data), pre: true
    )
  end

  def test_pre_verify_without_loaded_checks_blocks
    data = pre_data(issue_body: automation + evidence(subject: "issue:39", merged: false))
    data["pull_requests"].first.delete("checks")
    report = SebasAgents::Verifier.verify_merge(10, 39, SebasAgents::Model::Snapshot.from_hash(data), pre: true)
    assert(report.blockers.any? { |i| i.message.include?("CI 检查未随快照取回") },
      report.items.map(&:message).inspect)
  end

  # 两阶段登记的合并前块：merged_into_main=false 且无 merge_commit，应通过。
  def test_pre_passes_with_two_phase_block
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    report = run_pre(pre_data(issue_body: body))
    assert report.pass?, "合并前块应通过，实际 blocked: #{report.blockers.map(&:message)}"
  end

  # Evidence 已退出阻塞链（#326）：没有 Evidence 块不再是合并前置。
  def test_pre_passes_without_evidence
    report = run_pre(pre_data(issue_body: automation))
    assert report.pass?, "缺 Evidence 不得阻塞：#{report.blockers.map(&:message)}"
  end

  # Evidence 是不可变档案（#326）：正文里即使有伪造的 merged_into_main=true
  # 或缺 untested 声明，合并前自检也不再读它——历史块不改变任何判定。
  def test_pre_ignores_evidence_claims
    body = automation + evidence(subject: "issue:39", merged: true, source: "workflow", untested: ["x"])
    report = run_pre(pre_data(issue_body: body))
    assert report.pass?, "历史 Evidence 声明不得阻塞：#{report.blockers.map(&:message)}"
    assert report.blockers.empty?
  end

  def test_pre_blocks_on_unresolved_thread
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body, pr_extra: {"review_threads" => [{"isResolved" => false}]})
    report = run_pre(data)
    refute report.pass?
    assert(report.blockers.map(&:message).any? { |m| m.include?("未解决 review thread") })
  end

  # 空 checks 不能算「全绿」。
  def test_pre_blocks_on_empty_checks
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body, pr_extra: {"checks" => []})
    report = run_pre(data)
    refute report.pass?
    assert(report.blockers.map(&:message).any? { |m| m.include?("没有任何 CI 检查记录") })
  end

  # 只收到第三方审阅的 check 不是门禁读数：与空 checks 同口径阻断，
  # 否则「没看见 CI」会被当成「全绿」。
  def test_pre_blocks_when_only_advisory_checks_present
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body, pr_extra: {
      "checks" => [{"name" => "CodeRabbit", "status" => "IN_PROGRESS", "conclusion" => nil}]
    })
    report = run_pre(data)
    refute report.pass?
    assert(report.blockers.map(&:message).any? { |m| m.include?("没有任何 CI 检查记录") })
  end

  # 必检被旧 workflow 判为 SKIPPED 时不能冒充成功（#316 的切换窗口）。
  def test_pre_blocks_when_required_check_was_skipped
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body)
    skipped = data["pull_requests"].first["checks"].find { |c| c["name"] == "ameba" }
    skipped["conclusion"] = "SKIPPED"
    report = run_pre(data)
    refute report.pass?
    messages = report.blockers.map(&:message)
    assert(messages.any? { |m| m.include?("必检被跳过") && m.include?("ameba") })
    assert_equal 1, messages.count { |m| m.include?("ameba") },
      "同一必检只报告一次，不能在 pre 分支与公共分支各报一次"
  end

  def test_pre_blocks_when_required_check_context_is_missing
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body)
    data["pull_requests"].first["checks"].reject! { |c| c["name"] == "spec / windows-latest" }
    report = run_pre(data)
    refute report.pass?
    assert(report.blockers.map(&:message).any? do |m|
      m.include?("缺确定性必检结果") && m.include?("spec / windows-latest")
    end)
  end

  def test_required_pending_is_reported_once_in_each_mode
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body)
    pending = data["pull_requests"].first["checks"].find { |c| c["name"] == "ameba" }
    pending["status"] = "IN_PROGRESS"
    pending["conclusion"] = nil
    report = run_pre(data)
    assert_equal 1, report.items.count { |item| item.message.include?("未完成的检查") }
    assert(report.items.none? { |item| item.message.include?("缺确定性必检结果") })

    data["pull_requests"].first["state"] = "MERGED"
    data["pull_requests"].first["merged"] = true
    data["issues"].first["state"] = "CLOSED"
    data["issues"].first["state_reason"] = "COMPLETED"
    report = SebasAgents::Verifier.verify_merge(10, 39, SebasAgents::Model::Snapshot.from_hash(data))
    assert_equal 1, report.items.count { |item| item.message.include?("未完成的检查") }
    assert(report.items.none? { |item| item.message.include?("缺确定性必检结果") })
  end

  # advisory 进行中或失败都不拦合并前门禁；真实必检仍须实际成功。
  def test_pre_passes_with_pending_or_failed_advisory_check
    body = automation + evidence(subject: "issue:39", merged: false, source: "workflow")
    data = pre_data(issue_body: body, pr_extra: {
      "checks" => SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
        {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
      end + [
        {"name" => "CodeRabbit", "status" => "IN_PROGRESS", "conclusion" => nil}
      ]
    })
    report = run_pre(data)
    assert report.pass?, "advisory pending 应通过，实际 blocked: #{report.blockers.map(&:message)}"

    data["pull_requests"].first["checks"].last["status"] = "COMPLETED"
    data["pull_requests"].first["checks"].last["conclusion"] = "CANCELLED"
    report = run_pre(data)
    assert report.pass?, "advisory cancelled 不得阻断，实际 blocked: #{report.blockers.map(&:message)}"
  end
end
