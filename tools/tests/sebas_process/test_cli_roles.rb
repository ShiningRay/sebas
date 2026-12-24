# frozen_string_literal: true

# CLI 角色面：roles / --one-line / --prompt-only 的输出契约与 unknown 子命令。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class CliRolesTest < Minitest::Test
  include CliHelpers

  def test_unknown_command_returns_usage
    status, out, = run_cli(["nope"])
    assert_equal 2, status
    assert_includes out, "usage_error"
  end

  def test_roles_lists_all
    status, out, = run_cli(["roles"])
    assert_equal 0, status
    assert_includes out, "release-manager"
  end

  def test_role_prompt_uses_real_commands
    status, out, = run_cli(%w[roles implementer --json])
    assert_equal 0, status
    documented = JSON.parse(out)["commands"]
    help_out = StringIO.new
    SebasAgents::CLI.new(out: help_out, err: StringIO.new).run(["help"])
    documented.each do |command|
      subcommand = command.split[2]
      assert_includes help_out.string, subcommand
    end
  end

    def test_oneline_is_single_line_for_every_role
    %w[implementer verifier triager scribe release-manager maintainer].each do |role|
      status, out, = run_cli(["roles", role, "--one-line"])
      assert_equal 0, status, role
      assert_equal 1, out.lines.length, "#{role} 的一句话必须是一行"
      assert_includes out, "sebas"
    end
  end

  def test_oneline_all_roles
    status, out, = run_cli(%w[roles --one-line])
    assert_equal 0, status
    assert_equal SebasAgents::RolePrompts::ROLES.length, out.lines.length
    assert_includes out, "Implementer"
    assert_includes out, "Release Manager"
  end

  def test_oneline_names_the_first_command
    status, out, = run_cli(%w[roles implementer --one-line])
    assert_equal 0, status
    assert_includes out, "Implementer worker"
    assert_includes out, "禁止运行 `next` / `claim` / `unclaim` / `queue` / `merge`"
    assert_includes out, "Fixes #<N>"
    assert_includes out, "禁 force-push"
    refute_includes out, "ruby tools/sebas-process next"
  end

  def test_coordinator_mode_is_available_without_becoming_a_seventh_role
    refute_includes SebasAgents::RolePrompts::ROLES, "coordinator"
    assert_includes SebasAgents::RolePrompts::MODES, "coordinator"
    status, out, = run_cli(%w[roles coordinator --one-line])
    assert_equal 0, status
    assert_equal 1, out.lines.length
    assert_includes out, "ruby tools/sebas-process plan"
    assert_includes out, "Coordinator"
    status, out, = run_cli(%w[roles coordinator --prompt-only])
    assert_equal 0, status
    assert_includes out, "角色：sebas coordinator"
    assert_includes out, "权限边界"
    assert_includes out, "第一步"
    assert_includes out, "停止条件"
    assert_includes out, "退出码"
    status, out, = run_cli(%w[roles coordinator --json])
    assert_equal 0, status
    assert_equal true, JSON.parse(out)["mode"]
  end

  def test_coordinator_prompt_reuses_persistent_worker
    status, out, = run_cli(%w[roles coordinator --prompt-only])
    assert_equal 0, status
    assert_includes out, "## 持久 Worker 连续派卡（一卡一 PR 不变）"
    assert_includes out, "worker_capacity"
    assert_includes out, "orchestration send --to dispatch:<id>"
    assert_includes out, "不要重复 `worker-start`"
    assert_includes out, "worker A 失败不影响 B"
    assert_includes out, "禁止一个 PR 关联多张卡"
    status, out, = run_cli(%w[roles coordinator --one-line])
    assert_equal 0, status
    assert_includes out, "持久 Worker 连续派卡"
    assert_includes out, "不重复 worker-start"
  end

  def test_implementer_worker_prompt_waits_for_next_assignment
    status, out, = run_cli(%w[roles implementer --prompt-only])
    assert_equal 0, status
    assert_includes out, "## 连续派卡"
    assert_includes out, "等待 Coordinator 的下一 assignment"
    assert_includes out, "新的 worktree/branch"
    assert_includes out, "仍是一卡一 PR"
    status, out, = run_cli(%w[roles implementer --one-line])
    assert_equal 0, status
    assert_includes out, "等待 coordinator 的下一 assignment"
    assert_includes out, "仍一卡一 PR"
  end

  def test_scribe_prompt_describes_work_package_bundling
    status, out, = run_cli(%w[roles scribe --prompt-only])
    assert_equal 0, status
    assert_includes out, "## 工作包打包（B 模式）"
    assert_includes out, "work-package-bundling.md"
    assert_includes out, "子项不单独建 work_package 卡"
    assert_includes out, "1–3 pd"
    assert_includes out, "存量已拆卡不自动合并"
    status, out, = run_cli(%w[roles scribe --one-line])
    assert_equal 0, status
    assert_includes out, "work-package-bundling"
    assert_includes out, "总估时 1–3 pd"
  end

  def test_worker_and_verifier_prompts_cover_bundled_cards
    status, out, = run_cli(%w[roles implementer --prompt-only])
    assert_equal 0, status
    assert_includes out, "## 任务包卡（子项清单）"
    assert_includes out, "只开一个 PR"
    assert_includes out, "不自行创建子卡"
    status, out, = run_cli(%w[roles implementer --one-line])
    assert_equal 0, status
    assert_includes out, "若卡正文含子项清单（任务包卡）"
    status, out, = run_cli(%w[roles verifier --prompt-only])
    assert_equal 0, status
    assert_includes out, "## 任务包卡核验"
    assert_includes out, "整卡给一份结论"
    assert_includes out, "不因一卡多子项要求拆成多个 PR"
    status, out, = run_cli(%w[roles verifier --one-line])
    assert_equal 0, status
    assert_includes out, "任务包卡（正文含子项清单）按清单逐项核对"
  end

  def test_role_prompt_is_plain_text_ready_to_paste
    %w[implementer verifier triager scribe release-manager maintainer].each do |role|
      status, out, = run_cli(["roles", role, "--prompt-only"])
      assert_equal 0, status, role
      assert_includes out, "角色：sebas #{role}"
      assert_includes out, "权限边界"
      assert_includes out, "第一步"
      assert_includes out, "停止条件"
      assert_includes out, "退出码"
      refute out.start_with?("{"), "prompt-only 不应输出 JSON"
    end
  end

  def role_display(role)
    role.split("-").map(&:capitalize).join(" ")
  end

  def test_role_prompt_forbids_writes_for_read_only_roles
    %w[verifier].each do |role|
      _status, out, = run_cli(["roles", role, "--prompt-only"])
      assert_includes out, "只读"
      assert_includes out, "禁止："
    end
  end

  def test_prompt_only_requires_role
    status, out, = run_cli(%w[roles --prompt-only])
    assert_equal 2, status
    assert_includes out, "usage_error"
  end

  def test_roles_without_role_lists_all
    status, out, = run_cli(["roles"])
    assert_equal 0, status
    payload = JSON.parse(out)["roles"]
    assert_equal SebasAgents::RolePrompts::ROLES.sort, payload.keys.sort
  end
end
