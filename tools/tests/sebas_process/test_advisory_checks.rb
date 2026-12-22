# frozen_string_literal: true

# #317：advisory 的任何状态和结论都不进 CI；确定性检查不被顺带豁免。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class AdvisoryChecksTest < Minitest::Test
  def pr_with(*checks)
    SebasAgents::Model::PullRequest.from_hash({"number" => 1, "checks" => checks})
  end

  def rabbit(status:, conclusion: nil)
    {"name" => "CodeRabbit", "status" => status, "conclusion" => conclusion}
  end

  def spec(status:, conclusion: nil)
    {"name" => "spec / ubuntu-latest", "status" => status, "conclusion" => conclusion}
  end

  def test_any_advisory_status_and_conclusion_is_exempt
    [rabbit(status: "in_progress"), rabbit(status: "queued"),
      rabbit(status: "completed", conclusion: "cancelled"),
      rabbit(status: "completed", conclusion: "failure"),
      rabbit(status: "completed", conclusion: "timed_out")].each do |check|
      pr = pr_with(check, spec(status: "completed", conclusion: "success"))
      assert pr.green?, "advisory 不得阻塞 CI：#{check.inspect}"
      assert_empty pr.pending_checks
      assert_empty pr.failing_checks
    end
  end

  def test_advisory_does_not_count_as_gate_evidence
    pr = pr_with(rabbit(status: "completed", conclusion: "success"))
    refute pr.green?, "只有 bot success 不等于跑过确定性 CI"
    assert_empty pr.gate_checks
  end

  def test_required_contexts_missing_or_unsuccessful_are_blocking
    checks = SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end
    assert_empty SebasAgents::AdvisoryChecks.unsatisfied_required(checks)

    assert_equal ["spec / windows-latest"], SebasAgents::AdvisoryChecks.unsatisfied_required(
      checks.reject { |check| check["name"] == "spec / windows-latest" }
    )
    checks[2]["conclusion"] = "SKIPPED"
    assert_equal ["ameba"], SebasAgents::AdvisoryChecks.unsatisfied_required(checks)
  end

  def test_advisory_does_not_relax_required_check_assessment
    checks = SebasAgents::AdvisoryChecks::REQUIRED_CONTEXTS.map do |name|
      {"name" => name, "status" => "COMPLETED", "conclusion" => "SUCCESS"}
    end
    checks << rabbit(status: "completed", conclusion: "cancelled")
    assert_empty SebasAgents::AdvisoryChecks.unsatisfied_required(checks)
  end

  def test_real_pending_and_failure_remain_blocking
    pending = pr_with(spec(status: "in_progress"),
      rabbit(status: "completed", conclusion: "cancelled"))
    refute pending.green?
    assert_equal 1, pending.pending_checks.length

    failure = pr_with(spec(status: "completed", conclusion: "failure"),
      rabbit(status: "completed", conclusion: "success"))
    refute failure.green?
    assert_equal 1, failure.failing_checks.length
  end
end
