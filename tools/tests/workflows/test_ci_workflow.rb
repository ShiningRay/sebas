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

  # --- 增量粒度判定（#310）---

  SCRIPT = ".github/scripts/changes_detect.sh"
  BUILD_GATE = "needs.changes.outputs.code == 'true' && needs.changes.outputs.code_incremental != 'false'"
  SKIP_GATE = "needs.changes.outputs.code != 'true' || needs.changes.outputs.code_incremental == 'false'"

  def detect_step
    jobs.dig("changes", "steps").find { |step| step["id"] == "detect" }
  end

  # 判定逻辑只活在脚本里：workflow 内联副本会漂移，行为矩阵测试只测脚本一份。
  def test_detect_logic_lives_in_the_script
    assert File.exist?(File.join(ROOT, SCRIPT)), "#{SCRIPT} 必须存在"
    assert_includes detect_step["run"], SCRIPT, "detect 步必须调用脚本而不是内联逻辑"
  end

  def test_changes_exposes_incremental_output
    outputs = jobs.dig("changes", "outputs")
    assert_equal "${{ steps.detect.outputs.code }}", outputs["code"]
    assert_equal "${{ steps.detect.outputs.code_incremental }}", outputs["code_incremental"]
  end

  # 构建步门禁：code 且增量都含 build-relevant 才真跑；增量纯文档跳过。
  # Checkout 步无条件（不进断言）；任何带 if 的非 Skip 步都必须是组合门禁。
  def test_build_steps_require_code_and_incremental
    %w[spec lint].each do |job|
      steps = jobs.dig(job, "steps")
      build = steps.select { |step| step["if"] && !step["name"].to_s.start_with?("Skip") }
      assert_operator build.length, :>, 0, "#{job} 必须有构建步"
      build.each do |step|
        assert_equal BUILD_GATE, step["if"],
          "#{job}/#{step["name"]} 的门禁必须是 code && code_incremental 组合"
      end
    end
  end

  # 必检占位：Skip 步在「纯文档 PR」与「增量纯文档」两种情况下都要置绿，
  # 分支保护看到的仍是成功，不阻塞也不伪造。
  def test_skip_steps_cover_both_skip_paths
    %w[spec lint].each do |job|
      skip_step = jobs.dig(job, "steps").find { |step| step["name"].start_with?("Skip") }
      refute_nil skip_step, "#{job} 必须保留占位 Skip 步"
      assert_equal SKIP_GATE, skip_step["if"]
    end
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
