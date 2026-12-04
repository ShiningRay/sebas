# frozen_string_literal: true

# changes_detect.sh 的行为矩阵（#310）。
#
# 真实 git 仓库上驱动脚本：PR 级 diff（三点）与本次 push 增量（两点）分别判定，
# 增量纯文档时矩阵跳过、必检由 Skip 步占位置绿。全部基于 tmpdir，不触网。

require "fileutils"
require "json"

require_relative "../support/boot"

class ChangesDetectTest < Minitest::Test
  SCRIPT = File.expand_path("../../../.github/scripts/changes_detect.sh", __dir__)
  ZERO_SHA = "0" * 40
  MISSING_SHA = "1234567890123456789012345678901234567890"

  def setup
    @dir = Dir.mktmpdir
    git("init", "-q", "-b", "main")
    git("config", "user.email", "t@example.com")
    git("config", "user.name", "t")
    write("src/x.cr", "module X\nend\n")
    write("CHANGELOG.md", "# Changelog\n\n## [Unreleased]\n")
    commit("base")
    @base = head
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.exist?(@dir)
  end

  def git(*argv)
    Dir.chdir(@dir) { system("git", *argv) || raise("git #{argv.join(' ')} failed") }
  end

  def head
    Dir.chdir(@dir) { `git rev-parse HEAD`.strip }
  end

  def write(path, content)
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, content)
  end

  def commit(message, files: nil)
    Array(files).each { |path, content| write(path, content) }
    git("add", "-A")
    git("commit", "-q", "-m", message)
  end

  # 环境矩阵驱动：返回 {code:, code_incremental:}，脚本失败即断言失败。
  def detect(event_name:, before: "", after: nil, base_sha: nil)
    after ||= head
    output = File.join(@dir, "github-output.txt")
    File.delete(output) if File.exist?(output)
    env = {
      "EVENT_NAME" => event_name,
      "EVENT_BEFORE" => before,
      "EVENT_AFTER" => after,
      "PR_BASE_SHA" => base_sha.to_s
    }
    pid = Dir.chdir(@dir) do
      spawn(env.merge({ "GITHUB_OUTPUT" => output }), "bash", SCRIPT,
        out: File.join(@dir, "detect.out"), err: File.join(@dir, "detect.err"))
    end
    _, status = Process.wait2(pid)
    assert status.success?, "script failed: #{File.read(File.join(@dir, 'detect.err'))}"
    File.read(output).each_line.with_object({}) do |line, acc|
      key, value = line.strip.split("=", 2)
      acc[key] = value
    end
  end

  # --- pull_request ---

  # 核心场景（#310）：PR 整体含 src（code=true），本次 push 只补文档
  # （increment=false）→ 矩阵跳过。
  def test_pr_docs_only_increment_skips_matrix
    commit("add src", files: { "src/y.cr" => "module Y\nend\n" })
    before = head
    commit("docs only", files: { "docs/g.md" => "g\n" })

    out = detect(event_name: "pull_request", before: before, base_sha: @base)

    assert_equal "true", out["code"], "PR 级含 src，门禁口径不变"
    assert_equal "false", out["code_incremental"], "本次 push 仅文档，增量应判跳过"
  end

  def test_pr_src_increment_runs_matrix
    commit("docs", files: { "docs/g.md" => "g\n" })
    before = head
    commit("add src", files: { "src/y.cr" => "module Y\nend\n" })

    out = detect(event_name: "pull_request", before: before, base_sha: @base)

    assert_equal "true", out["code"]
    assert_equal "true", out["code_incremental"]
  end

  # opened 首推没有 before（空串）：增量基线不可用，fail-open 全量。
  def test_pr_opened_without_before_fails_open
    commit("add src", files: { "src/y.cr" => "module Y\nend\n" })

    out = detect(event_name: "pull_request", before: "", base_sha: @base)

    assert_equal "true", out["code"]
    assert_equal "true", out["code_incremental"]
  end

  # 新分支首推的 before 为全零：同上 fail-open。
  def test_pr_zero_before_fails_open
    commit("docs", files: { "docs/g.md" => "g\n" })

    out = detect(event_name: "pull_request", before: ZERO_SHA, base_sha: @base)

    assert_equal "true", out["code_incremental"]
  end

  # 强推回退后 before 指向不可达对象：fail-open 全量，不因读不到基线误判纯文档。
  def test_pr_unreachable_before_fails_open
    commit("docs", files: { "docs/g.md" => "g\n" })

    out = detect(event_name: "pull_request", before: MISSING_SHA, base_sha: @base)

    assert_equal "true", out["code_incremental"]
  end

  # 安全红线：.github/ 自身变更在增量里恒判 build-relevant，workflow 改动
  # 不许被增量过滤掉。
  def test_github_dir_in_increment_always_relevant
    commit("docs", files: { "docs/g.md" => "g\n" })
    before = head
    commit("workflow", files: { ".github/workflows/ci.yml" => "jobs: {}\n" })

    out = detect(event_name: "pull_request", before: before, base_sha: @base)

    assert_equal "true", out["code_incremental"], ".github/ 增量必须跑全量门禁"
  end

  # 上下文/文件头不参与判定：patch 里 `## [Unreleased]` 之类上下文行不命中。
  def test_pr_level_docs_only_is_false
    commit("docs only", files: { "docs/g.md" => "g\n", "README.md" => "r\n" })

    out = detect(event_name: "pull_request", before: "", base_sha: @base)

    assert_equal "false", out["code"], "纯文档 PR 的 PR 级判定仍是 false（矩阵本来就不跑）"
  end

  # --- push ---

  def test_push_docs_only_is_false
    commit("docs", files: { "docs/g.md" => "g\n" })
    after = head
    before = Dir.chdir(@dir) { `git rev-parse HEAD~1`.strip }

    out = detect(event_name: "push", before: before, after: after)

    assert_equal "false", out["code"]
    assert_equal "false", out["code_incremental"]
  end

  def test_push_src_is_true
    commit("add src", files: { "src/y.cr" => "module Y\nend\n" })
    after = head
    before = Dir.chdir(@dir) { `git rev-parse HEAD~1`.strip }

    out = detect(event_name: "push", before: before, after: after)

    assert_equal "true", out["code"]
    assert_equal "true", out["code_incremental"]
  end

  def test_push_zero_before_fails_open
    commit("docs", files: { "docs/g.md" => "g\n" })

    out = detect(event_name: "push", before: ZERO_SHA)

    assert_equal "true", out["code"]
    assert_equal "true", out["code_incremental"]
  end

  # --- workflow_dispatch ---

  def test_dispatch_always_full_gate
    out = detect(event_name: "workflow_dispatch")

    assert_equal "true", out["code"]
    assert_equal "true", out["code_incremental"]
    assert_equal "true", out["e2e"], "手动触发时 e2e 静态检查也要跑（fail-open）"
  end

  # --- 顶层 e2e（M6.9-WP2 #534）---

  # 纯 e2e/ 改动：不触发 spec 矩阵（code=false），但 e2e 静态检查要跑。
  def test_e2e_only_change_runs_e2e_checks_without_code_matrix
    commit("e2e docs", files: { "e2e/README.md" => "# e2e\n" })

    out = detect(event_name: "push", before: Dir.chdir(@dir) { `git rev-parse HEAD~1`.strip })

    assert_equal "false", out["code"], "e2e/ 不在 build_relevant，不该拉起三平台 spec"
    assert_equal "true", out["e2e"], "纯 e2e/ 改动必须触发 e2e 静态检查"
  end

  # 检查器自己与它依赖的接线（Makefile / ci.yml / 本脚本）也算 e2e 面：
  # 只认 ^e2e/ 时改这些不会跑检查，等于检查器不受检（核验方实测指出）。
  def test_e2e_checker_and_wiring_are_covered
    [
      "tools/tests/e2e/test_spec_hermetic.rb",
      "Makefile",
      ".github/scripts/changes_detect.sh",
      ".github/workflows/ci.yml",
    ].each do |path|
      commit("touch #{path}", files: { path => "placeholder\n" })
      out = detect(event_name: "push", before: Dir.chdir(@dir) { `git rev-parse HEAD~1`.strip })

      assert_equal "true", out["e2e"], "改 #{path} 之后必须跑 e2e 静态检查"
    end
  end

  def test_docs_only_change_keeps_e2e_off
    commit("docs", files: { "docs/g.md" => "g\n" })

    out = detect(event_name: "push", before: Dir.chdir(@dir) { `git rev-parse HEAD~1`.strip })

    assert_equal "false", out["e2e"], "纯文档改动不该拉起 e2e 静态检查"
  end
end
