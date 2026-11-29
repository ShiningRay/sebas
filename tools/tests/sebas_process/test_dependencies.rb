# frozen_string_literal: true

# 依赖单源（#315 / WP #331）：执行依赖只认 GitHub 原生 blocked_by；
# 正文里的链接、数字、标题与自然语言不改变调度结果；
# Automation 的 depends_on / kind 残留按结构非法拒绝；gate: 前置废除。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class DependencyReconciliationTest < Minitest::Test
  include SnapshotHelpers

  def test_completed_dependency_unlocks
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "COMPLETED")
    ])
    action = select(data)
    assert_equal "claim_issue", action.action
    assert_equal 1, action.issue
  end

  def test_closed_not_planned_does_not_unlock
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "NOT_PLANNED")
    ])
    assert_equal "blocked", select(data).action
  end

  def test_open_dependency_blocks
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1]), blocked_by: [9]),
      issue(9, body: "", state: "OPEN")
    ])
    assert_equal "blocked", select(data).action
  end

  # 正文里的 #N 不再参与任何判定（单源化核心契约）：
  # prose 写了 #3 而原生 blocked_by 为空 → 照常就绪，不产生 invalid_plan。
  def test_prose_issue_numbers_do_not_affect_scheduling
    body = automation(order: [4, 1]) + "\n## 依赖\n\nWP1（#3）。另见 #35 开工条件。\n"
    data = snapshot(issues: [
      issue(4, body: body, blocked_by: []),
      issue(3, body: "", state: "CLOSED", state_reason: "COMPLETED")
    ])
    assert_equal "claim_issue", select(data).action
  end

  # 任意编辑正文（含增删 #N、改标题、写自然语言）不改变依赖闭包与就绪集。
  def test_body_edits_do_not_change_dependencies
    base = {issues: [
      issue(4, body: automation(order: [4, 1]), blocked_by: [3]),
      issue(3, body: "", state: "OPEN")
    ]}
    assert_equal "blocked", select(snapshot(**base)).action

    edited = {issues: [
      issue(4, body: automation(order: [4, 1]) + "\n## 依赖\n\n前置 #9 与 #12 已就绪（另见 #35）。\n",
        blocked_by: [3]),
      issue(3, body: "", state: "OPEN")
    ]}
    assert_equal "blocked", select(snapshot(**edited)).action
  end

  # Automation 残留 depends_on：结构非法（旧卡未迁移不得装作已迁移）。
  def test_legacy_depends_on_is_invalid
    body = "```json automation\n#{JSON.pretty_generate({"schema" => 1, "order" => [4, 1], "depends_on" => [9], "external" => []})}\n```\n"
    data = snapshot(issues: [
      issue(1, body: body, blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "COMPLETED")
    ])
    action = select(data)
    assert_equal "blocked", action.action
    row = action.excluded.find { |item| item["issue"] == 1 }
    assert_includes row["reason"], "depends_on 已废除"
  end

  # Automation 残留 kind：结构非法（kind 走互斥 label）。
  def test_legacy_kind_is_invalid
    body = "```json automation\n#{JSON.pretty_generate({"schema" => 1, "kind" => "work_package", "order" => [4, 1], "external" => []})}\n```\n"
    data = snapshot(issues: [issue(1, body: body)])
    action = select(data)
    assert_equal "blocked", action.action
    row = action.excluded.find { |item| item["issue"] == 1 }
    assert_includes row["reason"], "kind 已废除"
  end

  # gate: 前置废除：原生 blocked_by 只可能是整数编号，残留 gate 声明无处安放——
  # 正文写 gate: 字样不产生任何调度效果。
  def test_gate_mention_in_body_has_no_scheduling_effect
    body = automation(order: [4, 1]) + "\n前置：gate:m5（已废除）。\n"
    data = snapshot(issues: [issue(1, body: body)])
    assert_equal "claim_issue", select(data).action
  end

  # 迁移期 external：数组自身为唯一声明，停止判定并阻塞（#315/#332 迁移）。
  def test_external_declaration_blocks_pending_migration
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1], external: ["8"]))
    ])
    action = select(data)
    assert_equal "blocked", action.action
    assert_includes action.excluded.map { |e| e["reason"] }.join("；"), "external:8"
  end

  # 单卡前置上限 100：超过即依赖图非法（fail-closed）。
  def test_dependency_cap_is_invalid
    deps = (2..102).to_a
    issues = deps.map { |n| issue(n, body: "", state: "CLOSED", state_reason: "COMPLETED") }
    data = snapshot(issues: issues + [issue(1, body: automation(order: [1]), blocked_by: deps)])
    action = select(data)
    assert_equal "invalid_plan", action.action
    assert_includes action.reason, "超过上限"
  end

  # 上限内的大依赖集正常工作。
  def test_dependencies_at_cap_are_legal
    deps = (2..101).to_a
    issues = deps.map { |n| issue(n, body: "", state: "CLOSED", state_reason: "COMPLETED") }
    data = snapshot(issues: issues + [issue(1, body: automation(order: [1]), blocked_by: deps)])
    assert_equal "claim_issue", select(data).action
  end
end
