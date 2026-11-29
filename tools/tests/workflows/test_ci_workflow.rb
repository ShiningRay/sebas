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

  # --- 增量粒度判定（#310 + #335 review 守卫）---

  SCRIPT = ".github/scripts/changes_detect.sh"
  # 双臂 Skip（#335 review 三轮）：code=false（整 PR 纯文档）直通占位——原
  # 快速路径，无构建面即无需守卫；code=true 时才看「增量纯文档且上一 head
  # 已验证」三条件。构建步是其否定式（正写：code 且「增量含 code 或缺证」）。
  SKIP_GATE = "needs.changes.outputs.code != 'true' || (needs.changes.outputs.code_incremental == 'false' && needs.changes.outputs.verified_before == 'true')"
  BUILD_GATE = "needs.changes.outputs.code == 'true' && (needs.changes.outputs.code_incremental != 'false' || needs.changes.outputs.verified_before != 'true')"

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

  # 构建步门禁（正写）：code=true 且「增量含 code 或上一 head 缺证」才真跑；
  # code=false 沿用原快速路径直接占位。缺证 = 查无记录/未完成/被取消。
  def test_build_steps_require_code_and_incremental_and_verified_head
    %w[spec lint].each do |job|
      steps = jobs.dig(job, "steps")
      build = steps.select { |step| step["if"] && !step["name"].to_s.start_with?("Skip") }
      assert_operator build.length, :>, 0, "#{job} 必须有构建步"
      build.each do |step|
        assert_equal BUILD_GATE, step["if"],
          "#{job}/#{step["name"]} 的门禁必须是双臂条件的否定式"
      end
    end
  end

  # 必检占位：code=false 直通；code=true 时只有「增量纯文档且上一 head 已
  # 验证」才置绿——src 失败后补文档不得借 Skip 漂绿，分支保护不受阻塞。
  def test_skip_steps_only_on_verified_head
    %w[spec lint].each do |job|
      skip_step = jobs.dig(job, "steps").find { |step| step["name"].start_with?("Skip") }
      refute_nil skip_step, "#{job} 必须保留占位 Skip 步"
      assert_equal SKIP_GATE, skip_step["if"]
    end
  end

  # verified_before 守卫（#335 review 两轮 Major）：查上一个 head 的成功 CI
  # 记录 + base 未变（main 侧无更新运行）；步骤只在增量纯文档时运行。
  def test_verify_prev_guard_wiring
    outputs = jobs.dig("changes", "outputs")
    assert_equal "${{ steps.verify_prev.outputs.verified_before }}", outputs["verified_before"]

    step = jobs.dig("changes", "steps").find { |s| s["id"] == "verify_prev" }
    refute_nil step, "changes 必须有 verify_prev 守卫步"
    assert_equal "steps.detect.outputs.code_incremental == 'false'", step["if"]
    assert_includes step["env"].keys, "GH_TOKEN"
    assert_includes step["env"].keys, "EVENT_NAME"
    assert_includes step["run"], "head_sha=$EVENT_BEFORE"
    assert_includes step["run"], '"success"'
    # base 未变判据：main 侧最近运行晚于成功记录即 fail-closed 跑矩阵。
    assert_includes step["run"], "branch=main"
    assert_includes step["run"], "pull_request"
    assert_includes step["run"], 'Base may have advanced'
  end

  # 守卫需要读 Actions 运行记录：changes job 必须显式声明 actions: read
  #（最小权限；contents: read 显式保留，避免 job 级声明顶掉顶层默认）。
  def test_changes_job_permissions_are_minimal
    perms = jobs.dig("changes", "permissions")
    assert_equal "read", perms["contents"]
    assert_equal "read", perms["actions"]
    assert_nil perms["pull-requests"]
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
