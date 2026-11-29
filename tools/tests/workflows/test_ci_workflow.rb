# frozen_string_literal: true

# ci.yml 的确定性依赖与 AI review 解耦契约（#317）。
# spec/ameba 若重新依赖第三方审查，YAML 本身仍可能合法，必须靠测试防止回归。

require_relative "../support/boot"

class CiWorkflowTest < Minitest::Test
  ROOT = File.expand_path("../../..", __dir__)
  WORKFLOW = File.join(ROOT, ".github", "workflows", "ci.yml")
  GATE = "await-review"

  def workflow
    @workflow ||= YAML.safe_load_file(WORKFLOW)
  end

  def jobs
    workflow["jobs"]
  end

  def needs_of(job)
    Array(jobs.dig(job, "needs"))
  end

  def test_no_review_gate_job_or_late_rerun
    refute jobs.key?(GATE), "advisory review 不得保留 CI 门闸 job"
    refute File.exist?(File.join(ROOT, ".github/workflows/await-review-rerun.yml")),
      "advisory review 不需要迟到补判"
    refute File.exist?(File.join(ROOT, "tools/await_review.rb")),
      "不再维护读取模型文案的门闸脚本"
  end

  def test_required_checks_depend_only_on_changes
    %w[spec lint].each do |job|
      assert_equal ["changes"], needs_of(job),
        "#{job} 必须与第三方 review 并行，只依赖确定性 changes"
    end
  end

  def test_all_jobs_have_deterministic_dependencies
    jobs.each do |name, job|
      refute_includes needs_of(name), GATE, "#{name} 不得依赖已删除的 review 门闸"
      assert_nil job.dig("permissions", "pull-requests") if %w[spec lint].include?(name)
    end
  end

  def test_documented_required_checks_exclude_review
    doc = File.read(File.join(ROOT, "docs/design/process/development-workflow.md"), encoding: "UTF-8")
    required = doc.lines.find { |line| line.include?("必检 contexts") }
    refute_nil required, "development-workflow.md 必须记录实际必检"
    refute_includes required, GATE
    ["spec / ubuntu-latest", "spec / macos-latest", "spec / windows-latest", "ameba", "verify"].each do |name|
      assert_includes required, "`#{name}`"
    end
  end

  def test_top_level_permissions_stay_read_only
    assert_equal({"contents" => "read"}, workflow["permissions"])
  end

  def test_all_actions_are_sha_pinned
    unpinned = []
    collect(jobs, unpinned)
    assert_empty unpinned, "所有 action 必须 SHA 钉版：#{unpinned.inspect}"
  end

  def collect(node, acc)
    case node
    when Hash
      node.each do |key, value|
        if key == "uses" && value.is_a?(String) && !value.start_with?("./")
          acc << value unless value.match?(/@[0-9a-f]{40}\z/)
        else
          collect(value, acc)
        end
      end
    when Array
      node.each { |item| collect(item, acc) }
    end
  end

  def test_triggers_unchanged
    triggers = workflow["on"] || workflow[true]
    assert_equal ["main"], triggers.dig("push", "branches")
    assert_equal ["main"], triggers.dig("pull_request", "branches")
    assert triggers.key?("workflow_dispatch")
  end

  def test_concurrency_cancels_only_pull_requests
    concurrency = workflow["concurrency"]
    assert_equal "ci-${{ github.ref }}", concurrency["group"]
    assert_equal "${{ github.event_name == 'pull_request' }}",
      concurrency["cancel-in-progress"],
      "PR 新推送取消旧轮，但 main CI 不能被后续 push 顶掉"
  end

  def test_comment_explains_advisory_parallelism
    text = File.read(WORKFLOW, encoding: "UTF-8")
    assert_includes text, "第三方 review 并行"
    assert_includes text, "模型建议不进入 needs"
  end
end
