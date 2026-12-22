# frozen_string_literal: true

# #508 回归：本仓库没有 classic branch protection（GET /branches/main/protection
# 恒 404），旧实现把「未配置」当成命令失败，合并队列的 merge 步每次都崩、
# 只能人工 `gh pr merge`。现在 404 降级为仓库固定四项必检（spec×2 + ameba +
# verify；2026-12-22 起 macOS 腿 macos-ci 暂停），其余错误仍然 fail-closed——
# 「没配置」≠「读不到」≠「没有必检」。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class RequiredChecksFallbackTest < Minitest::Test
  SHA = "a" * 40

  # 按 argv 分发响应：protection 端点可配置成 404 / 其它错误 / 正常清单。
  class DispatchRunner
    attr_reader :argvs

    def initialize(protection: :absent, check_runs: [], statuses: [])
      @protection = protection
      @check_runs = check_runs
      @statuses = statuses
      @argvs = []
    end

    def json!(*argv)
      @argvs << argv
      path = argv.join(" ")
      if path.include?("protection/required_status_checks")
        case @protection
        when :absent
          raise SebasAgents::CommandError.new("命令失败：gh api ...", command: argv,
            stderr: "gh: Not Found (HTTP 404)")
        when :error
          raise SebasAgents::CommandError.new("命令失败：gh api ...", command: argv,
            stderr: "gh: Bad credentials (HTTP 401)")
        else
          @protection
        end
      elsif path.include?("/check-runs")
        {"total_count" => @check_runs.length, "check_runs" => @check_runs}
      elsif path.include?("/status")
        {"total_count" => @statuses.length, "statuses" => @statuses}
      elsif path.include?("/commits/")
        {"commit" => {"committer" => {"date" => "2026-12-05T00:00:00Z"}}}
      else
        raise "未预期的请求：#{path}"
      end
    end
  end

  def gateway(runner)
    SebasAgents::GithubGateway.new(runner, repo: "o/r")
  end

  def green_runs
    SebasAgents::GithubGateway::DEFAULT_REQUIRED_CONTEXTS.map do |context|
      {"name" => context, "status" => "completed", "conclusion" => "success",
       "completed_at" => "2026-12-05T00:10:00Z", "app" => {"id" => 1}}
    end
  end

  def test_protection_404_falls_back_to_default_required_contexts
    data = gateway(DispatchRunner.new(check_runs: green_runs))
      .fetch_commit_required_checks(SHA)

    assert_equal true, data["protection_missing"]
    assert_equal SebasAgents::GithubGateway::DEFAULT_REQUIRED_CONTEXTS, data["required"].map { |c| c["context"] }
    assert_equal green_runs.length, data["check_runs"]["check_runs"].length

    result = SebasAgents::MainChecks.evaluate(
      required: data["required"], check_runs: data["check_runs"], statuses: data["statuses"],
      merged_at: data["commit_date"]
    )
    assert result.green?, "404 降级后，main 上四项必检全绿应放行（#{result.reason}）"
  end

  def test_protection_404_still_blocks_on_failed_required_check
    runs = green_runs.reject { |run| run["name"] == "ameba" } + [
      {"name" => "ameba", "status" => "completed", "conclusion" => "failure",
       "completed_at" => "2026-12-05T00:10:00Z", "app" => {"id" => 1}}
    ]
    data = gateway(DispatchRunner.new(check_runs: runs)).fetch_commit_required_checks(SHA)
    result = SebasAgents::MainChecks.evaluate(
      required: data["required"], check_runs: data["check_runs"], statuses: data["statuses"],
      merged_at: data["commit_date"]
    )

    refute result.green?, "降级不等于放宽：必检失败必须停队"
    assert_equal "failed", result.state
  end

  def test_protection_404_with_missing_required_check_waits_not_green
    runs = green_runs.reject { |run| run["name"] == "verify" }
    data = gateway(DispatchRunner.new(check_runs: runs)).fetch_commit_required_checks(SHA)
    result = SebasAgents::MainChecks.evaluate(
      required: data["required"], check_runs: data["check_runs"], statuses: data["statuses"],
      merged_at: data["commit_date"]
    )

    refute result.green?, "缺项只能等待/超时，不能假绿"
    assert_includes %w[pending timeout], result.state
  end

  def test_non_404_protection_failure_still_raises
    runner = DispatchRunner.new(protection: :error, check_runs: green_runs)
    error = assert_raises(SebasAgents::CommandError) do
      gateway(runner).fetch_commit_required_checks(SHA)
    end
    assert_includes error.stderr.to_s, "Bad credentials"
  end

  def test_configured_protection_keeps_its_own_list
    protection = {"contexts" => ["ci"], "checks" => [{"context" => "ci", "app_id" => 7}]}
    runs = [{"name" => "ci", "status" => "completed", "conclusion" => "success",
             "completed_at" => "2026-12-05T00:10:00Z", "app" => {"id" => 7}}]
    data = gateway(DispatchRunner.new(protection: protection, check_runs: runs))
      .fetch_commit_required_checks(SHA)

    assert_equal false, data["protection_missing"]
    assert_equal [{"context" => "ci", "app_id" => 7}], data["required"]
    assert_equal 4, SebasAgents::GithubGateway::DEFAULT_REQUIRED_CONTEXTS.length
  end
end
