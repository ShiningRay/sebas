# frozen_string_literal: true

# auto-release.yml minor 轨「提交 → 建发版 PR → 自动合并 → 打 tag」的行为校验（#569）。
#
# v0.4.0 minor 发版连着失败两次：
#   ① run 47554298951——仓库未开「Allow GitHub Actions to create and approve pull
#      requests」，`gh pr create` 失败后 `2>/dev/null` 吞掉了原因，回退的
#      `gh pr view` 报「no pull requests found for branch」，定位被误导；
#   ② run 47554473486——手工建好 PR 后重跑，脚本在 main 上重新 commit bump 并强推
#      同名分支，non-fast-forward 拒绝。
# 修复把该阶段搬进 scripts/minor-release.sh，本测试锁三件事：
#   - workflow 侧必须走脚本，且 patch 轨不被牵连（两轨 if 互斥）；
#   - 建 PR 前先做权限预检，未开启时 fail-closed 且提示可操作入口；
#   - 重跑幂等：PR 已存在/已合并不重复 commit+push，tag 已存在整段跳过。
#
# 夹具用**真 git + 本地裸仓当 origin**（`git push` 打到 file:// 路径，行为与远端一致），
# 只把 `gh` 换成 PATH 里的假脚本。不用假 git：MSYS/Windows 上真 `git.exe` 位于
# winuxcmd 目录且优先级别更高，PATH 前置拦不住；导出 bash 函数又被 niu.exe 拒绝
# （`ignoring function definition attempt`）。

require_relative "../support/boot"
require "json"

class AutoReleaseMinorIdempotencyTest < Minitest::Test
  WORKFLOW = RepoPaths.join(".github", "workflows", "auto-release.yml")
  SCRIPT = RepoPaths.join("scripts", "minor-release.sh")

  NEXT_VERSION = "0.5.0"
  BRANCH = "chore/release-v0.5.0"
  TAG = "v0.5.0"

  MINOR_STEP = "Commit, tag, and push (minor release PR)"
  PATCH_STEP = "Commit, tag, and push (patch track)"
  DISPATCH_STEP = "Dispatch release.yml for the new tag"

  def steps
    @steps ||= YAML.safe_load_file(WORKFLOW).dig("jobs", "release", "steps")
  end

  def step(name)
    found = steps.find { |s| s["name"] == name }
    refute_nil found, "auto-release.yml 必须保留「#{name}」步骤"
    found
  end

  # --- workflow 契约 ---

  def test_minor_step_delegates_to_script
    run = step(MINOR_STEP)["run"]
    assert_includes run, "scripts/minor-release.sh",
      "minor 阶段必须交给 scripts/minor-release.sh（幂等与权限预检都在那里）"
    assert_includes run, "steps.bump.outputs.next", "脚本入参必须是算出的 next 版本"
    assert_includes step(MINOR_STEP).dig("env", "GH_TOKEN"), "secrets.GITHUB_TOKEN",
      "脚本要调 gh，必须注入 GITHUB_TOKEN"
  end

  def test_tracks_are_mutually_exclusive
    assert_includes step(MINOR_STEP)["if"], "steps.bump.outputs.track == 'minor'"
    assert_includes step(PATCH_STEP)["if"], "steps.bump.outputs.track == 'patch'",
      "patch 轨必须独立成步骤，否则 minor 的脚本会把 patch 也带进去"
    assert_includes step(PATCH_STEP)["run"], "[skip ci]",
      "patch 直推 main 必须保留 [skip ci] 防死循环"
  end

  def test_dispatch_respects_idempotent_skip
    assert_includes step(DISPATCH_STEP)["if"], "steps.minor.outputs.skip_dispatch != 'true'",
      "已打过 tag 的重跑不得重复 dispatch release.yml"
  end

  def test_script_never_force_pushes
    body = File.read(SCRIPT, encoding: "UTF-8")
    refute_match(/git push\s+(-f|--force)/, body,
      "发版脚本不得 force-push（AGENTS.md 安全红线；分支已存在时改为报错退出）")
    assert_includes body, 'git push origin "$BRANCH"'
  end

  def test_script_surfaces_pr_create_stderr
    body = File.read(SCRIPT, encoding: "UTF-8")
    offending = body.lines
      .reject { |line| line.lstrip.start_with?("#") }
      .select { |line| line.include?("gh pr create") && line.include?("2>/dev/null") }
    assert_empty offending, "gh pr create 的 stderr 不得再被吞掉——那是 #569 误导定位的直接原因"
    assert_includes body, "out=$(gh pr create", "必须用 2>&1 捕获输出"
    assert_includes body, "gh pr create 失败", "失败时必须把 gh 原始输出打出来"
  end

  # --- 夹具：真 git + 本地裸仓 origin + 假 gh ---

  FAKE_GH = <<~'BASH'
    # 假 gh：只实现脚本用到的子命令，行为由环境变量控制。
    # mergeCommit 返回仓库当前 HEAD——脚本随后 `git tag -a` 指向它，必须是真对象。
    printf 'gh %s\n' "$*" >> "${FAKE_GH_LOG:?}"
    case "$1 ${2:-}" in
      "api repos/{owner}/{repo}/actions/permissions/workflow")
        if [ "${FAKE_PERM_RC:-0}" != "0" ]; then
          echo "gh: Not Found (HTTP 404)" >&2
          exit "${FAKE_PERM_RC}"
        fi
        printf '%s\n' "${FAKE_PERM:-true}"
        ;;
      "repo view")
        echo "ShiningRay/sebas"
        ;;
      "pr list")
        if [ "${FAKE_PR_CREATE_RC:-0}" = "0" ] && [ -n "${FAKE_PR:-}" ]; then
          printf '%s\n' "${FAKE_PR}"
        fi
        ;;
      "pr create")
        if [ "${FAKE_PR_CREATE_RC:-0}" != "0" ]; then
          echo "pull request create failed: GraphQL: GitHub Actions is not permitted to create or approve pull requests." >&2
          exit "${FAKE_PR_CREATE_RC}"
        fi
        echo "https://github.com/ShiningRay/sebas/pull/999"
        # 与真 gh 一致：PR 出现后 pr list 才能查到它。
        export FAKE_PR="999	OPEN	https://github.com/ShiningRay/sebas/pull/999"
        ;;
      "pr view")
        case "${5:-}" in
          state) echo "${FAKE_PR_STATE:-MERGED}" ;;
          mergeCommit) git rev-parse HEAD ;;
          url) echo "https://github.com/ShiningRay/sebas/pull/999" ;;
          number) echo "999" ;;
          *) echo "" ;;
        esac
        ;;
      "pr merge"|"pr edit"|"workflow run")
        ;;
      *)
        echo "fake gh: unsupported $*" >&2
        exit 1
        ;;
    esac
  BASH

  def git(dir, *args)
    out, err, status = Open3.capture3("git", "-C", dir, *args)
    raise "git #{args.join(' ')} 失败：#{err}" unless status.success?
    out
  end

  def tracked_files
    {
      "shard.yml" => "name: sebas\nversion: 0.4.0\n",
      "src/version.cr" => %(module Sebas\n  VERSION = "0.4.0"\nend\n),
      "CHANGELOG.md" => "# Changelog\n\n## [Unreleased]\n\n## [0.4.0] - 2026-11-01\n",
    }
  end

  def bumped_files
    {
      "shard.yml" => "name: sebas\nversion: 0.5.0\n",
      "src/version.cr" => %(module Sebas\n  VERSION = "0.5.0"\nend\n),
      "CHANGELOG.md" => "# Changelog\n\n## [Unreleased]\n\n## [0.5.0] - 2026-12-08\n",
    }
  end

  def write_files(workspace, files)
    files.each do |relative, body|
      path = File.join(workspace, relative)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, body)
    end
  end

  # 建一个「main 已在 origin、工作区带着未提交 bump」的现场，等价于 workflow
  # 走到 minor 步骤时的状态。
  def with_scenario(bumped: true)
    Dir.mktmpdir do |dir|
      origin = File.join(dir, "origin.git")
      workspace = File.join(dir, "work")
      bin = File.join(dir, "bin")
      FileUtils.mkdir_p(bin)
      gh = File.join(bin, "gh")
      File.write(gh, FAKE_GH)
      FileUtils.chmod(0o755, gh)

      Open3.capture3("git", "init", "--bare", "--quiet", "--initial-branch=main", origin)
      Open3.capture3("git", "init", "--quiet", "--initial-branch=main", workspace)
      git(workspace, "config", "user.email", "release@example.com")
      git(workspace, "config", "user.name", "Release Bot")
      write_files(workspace, tracked_files)
      git(workspace, "add", "-A")
      git(workspace, "commit", "--quiet", "-m", "init")
      git(workspace, "remote", "add", "origin", origin)
      git(workspace, "push", "--quiet", "origin", "main")

      write_files(workspace, bumped_files) if bumped

      yield(dir: dir, workspace: workspace, origin: origin, bin: bin)
    end
  end

  def run_script(scenario, env: {})
    dir = scenario[:dir]
    workspace = scenario[:workspace]
    bin = scenario[:bin]
    log = File.join(dir, "gh.log")
    File.write(log, "")
    output = File.join(dir, "github-output")
    File.write(output, "")

    base_env = {
      "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH', '')}",
      "FAKE_GH_LOG" => log,
      "GITHUB_OUTPUT" => output,
      "MINOR_RELEASE_POLL_ATTEMPTS" => "1",
      "MINOR_RELEASE_POLL_INTERVAL" => "0",
      "GH_TOKEN" => "dummy-token",
    }
    out, err, status = Open3.capture3(
      base_env.merge(env), "bash", SCRIPT, NEXT_VERSION, chdir: workspace
    )
    [out, err, status.exitstatus, File.read(output, encoding: "UTF-8"),
     File.read(log, encoding: "UTF-8")]
  end

  def origin_refs(origin)
    out, _err, status = Open3.capture3(
      "git", "--git-dir", origin, "for-each-ref", "--format=%(refname)"
    )
    status.success? ? out.lines.map(&:strip) : []
  end

  # --- 行为矩阵 ---

  def test_missing_workflow_permission_fails_before_any_commit
    with_scenario do |s|
      head_before = git(s[:workspace], "rev-parse", "HEAD").strip
      out, err, status, _output, log = run_script(s, env: { "FAKE_PERM" => "false" })

      assert_equal 1, status, "权限未开启必须 fail-closed 退出 1"
      combined = out + err
      assert_includes combined, "Allow GitHub Actions to create and approve pull requests",
        "必须直接点名仓库设置项，而不是让 gh pr create 静默失败"
      assert_includes combined, "/settings/actions",
        "必须给出可操作入口（仓库 Actions 设置页）"
      assert_equal head_before, git(s[:workspace], "rev-parse", "HEAD").strip,
        "权限预检必须在任何提交之前"
      refute_includes log, "pr view", "不得再走「先建后查」的误导路径"
      refute origin_refs(s[:origin]).any? { |r| r.include?(BRANCH) }, "不得推送任何分支"
    end
  end

  def test_permission_probe_error_is_fail_closed
    with_scenario do |s|
      _out, err, status, = run_script(s, env: { "FAKE_PERM_RC" => "1" })
      assert_equal 1, status, "读不到权限时不得放行"
      assert_includes err, "无法读取仓库的 Actions workflow 权限"
    end
  end

  def test_fresh_run_commits_pushes_and_tags
    with_scenario do |s|
      out, err, status, output, log = run_script(s, env: { "FAKE_PERM" => "true" })

      assert_equal 0, status, "正常路径必须成功\nstdout:\n#{out}\nstderr:\n#{err}"
      refs = origin_refs(s[:origin])
      assert_includes refs, "refs/heads/#{BRANCH}", "发版分支必须推到 origin"
      assert_includes refs, "refs/tags/#{TAG}", "tag 必须推到 origin"

      subject = git(s[:origin], "--git-dir=.", "log", "-1", "--format=%s", BRANCH).strip
      assert_equal "chore(release): #{TAG}", subject
      bump = git(s[:origin], "--git-dir=.", "show", "#{BRANCH}:shard.yml")
      assert_includes bump, "version: 0.5.0", "推上去的必须是 bump 后的内容"

      assert_includes log, "pr create"
      assert_includes log, "pr merge --auto --squash 999"
      assert_includes out, "已推送 tag #{TAG}"
      assert_includes output, "skip_dispatch=false"
    end
  end

  def test_existing_tag_skips_everything
    with_scenario do |s|
      git(s[:workspace], "tag", "-a", TAG, "-m", TAG)
      head_before = git(s[:workspace], "rev-parse", "HEAD").strip

      _out, _err, status, output, log = run_script(s, env: { "FAKE_PERM" => "true" })

      assert_equal 0, status, "tag 已存在属正常重跑，退出码必须是 0"
      assert_includes output, "skip_dispatch=true", "已打 tag 的重跑不得重复 dispatch release.yml"
      assert_equal "", log, "tag 已存在时不应再调用 gh"
      assert_equal head_before, git(s[:workspace], "rev-parse", "HEAD").strip
    end
  end

  # 上一次运行已经 commit + push + 建好 PR，本次重跑（#569 的第二次失败现场）。
  # merged: true 时连 main 一起前进，模拟「PR 已合并」——此时 gh 返回的
  # mergeCommit 就是 main 的 HEAD，与真实发版现场一致。
  def prepared_branch(s, merged: false)
    git(s[:workspace], "add", "-A")
    git(s[:workspace], "commit", "--quiet", "-m", "chore(release): #{TAG}")
    git(s[:workspace], "push", "--quiet", "origin", "HEAD:refs/heads/#{BRANCH}")
    sha = git(s[:workspace], "rev-parse", "HEAD").strip
    if merged
      git(s[:workspace], "push", "--quiet", "origin", "HEAD:refs/heads/main")
    else
      git(s[:workspace], "reset", "--mixed", "--quiet", "origin/main")
    end
    sha
  end

  def test_existing_open_pr_skips_commit_and_push
    with_scenario do |s|
      sha = prepared_branch(s)
      _out, err, status, output, log = run_script(s, env: {
        "FAKE_PERM" => "true",
        "FAKE_PR" => "999\tOPEN\thttps://github.com/ShiningRay/sebas/pull/999",
      })

      assert_equal 0, status, "OPEN PR 的重跑必须成功\nstderr:\n#{err}"
      refute_includes log, "pr create", "PR 已存在时不得再建"
      assert_includes log, "pr merge --auto --squash 999", "应直接从合并轮询续做"
      assert_equal sha,
        git(s[:origin], "--git-dir=.", "rev-parse", BRANCH).strip,
        "不得重新 commit/push 覆盖已有分支（#569 第二次失败的根因）"
      assert_includes origin_refs(s[:origin]), "refs/tags/#{TAG}"
      assert_includes output, "skip_dispatch=false"
    end
  end

  def test_already_merged_pr_only_tags
    with_scenario do |s|
      sha = prepared_branch(s, merged: true)
      _out, err, status, _output, log = run_script(s, env: {
        "FAKE_PERM" => "true",
        "FAKE_PR" => "999\tMERGED\thttps://github.com/ShiningRay/sebas/pull/999",
        "FAKE_PR_STATE" => "MERGED",
      })

      assert_equal 0, status, "MERGED PR 的重跑必须成功\nstderr:\n#{err}"
      refute_includes log, "pr merge", "已合并的 PR 不再开 auto-merge"
      assert_equal sha,
        git(s[:origin], "--git-dir=.", "rev-parse", "refs/tags/#{TAG}^{commit}").strip,
        "tag 必须指向该 PR 的 merge commit"
    end
  end

  def test_remote_branch_with_same_content_is_reused
    with_scenario do |s|
      sha = prepared_branch(s)
      _out, err, status, _output, log = run_script(s, env: { "FAKE_PERM" => "true" })

      assert_equal 0, status, "远端分支内容一致时应复用而非报错\nstderr:\n#{err}"
      assert_includes log, "pr create", "复用分支后应继续建 PR"
      assert_equal sha,
        git(s[:origin], "--git-dir=.", "rev-parse", BRANCH).strip,
        "复用分支不得产生新提交"
    end
  end

  def test_diverged_remote_branch_refuses_without_force_push
    with_scenario do |s|
      git(s[:workspace], "checkout", "--quiet", "-b", "tmp-other")
      File.write(File.join(s[:workspace], "shard.yml"), "name: sebas\nversion: 9.9.9\n")
      git(s[:workspace], "commit", "--quiet", "-am", "other bump")
      git(s[:workspace], "push", "--quiet", "origin", "HEAD:refs/heads/#{BRANCH}")
      other = git(s[:workspace], "rev-parse", "HEAD").strip
      git(s[:workspace], "checkout", "--quiet", "main")

      _out, err, status, = run_script(s, env: { "FAKE_PERM" => "true" })

      assert_equal 1, status, "远端分支内容不同时必须拒绝"
      assert_includes err, "内容与本次 bump 不同", "必须直接说明分支已被占用"
      assert_includes err, "不 force-push", "必须点明为何不覆盖（安全红线）"
      assert_equal other,
        git(s[:origin], "--git-dir=.", "rev-parse", BRANCH).strip,
        "远端分支不得被覆盖"
    end
  end

  def test_pr_create_permission_error_stops_with_actionable_hint
    with_scenario do |s|
      _out, err, status, = run_script(s, env: {
        "FAKE_PERM" => "true",
        "FAKE_PR_CREATE_RC" => "1",
      })

      assert_equal 1, status
      assert_includes err, "gh pr create 失败", "必须原样打出 gh 的 stderr"
      assert_includes err,
        "GitHub Actions is not permitted to create or approve pull requests",
        "gh 原始错误必须可见（原实现 2>/dev/null 吞掉）"
      assert_includes origin_refs(s[:origin]), "refs/heads/#{BRANCH}",
        "分支已推送，修好后可重跑续做"
    end
  end

  def test_invalid_argument_is_rejected
    _out, err, status = Open3.capture3("bash", SCRIPT, "v0.5")
    assert_equal 2, status.exitstatus, "非法版本号必须以用法错误退出"
    assert_includes err, "用法"
  end
end
