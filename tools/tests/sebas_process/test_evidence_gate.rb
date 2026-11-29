# frozen_string_literal: true

# Evidence 退出依赖判定（#313 / WP #326）：完成语义只看 GitHub 原生状态，
# 历史 Evidence 块（无论可信、伪造、缺失）都不再改变解锁结论。
#
# 迁移前的旧语义（登记人白名单、正文一致性、untested 冻结）由 #328 连同
# policy/evidence.rb 一起删除；本文件固化的是退场后的行为契约。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class EvidenceGateTest < Minitest::Test
  include SnapshotHelpers

  # 缺 Evidence 的合法前置：closed completed 即解锁，可直接认领。
  def test_completed_dependency_without_evidence_unlocks
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "COMPLETED")
    ])
    action = select(data)
    assert_equal "claim_issue", action.action
    assert_equal 1, action.issue
  end

  # not_planned 冒充完成不得解锁。
  def test_not_planned_dependency_still_blocks
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "NOT_PLANNED")
    ])
    assert_equal "blocked", select(data).action
  end

  # open 前置继续阻塞。
  def test_open_dependency_still_blocks
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
      issue(9, body: "", state: "OPEN")
    ])
    assert_equal "blocked", select(data).action
  end

  # closed 但 state_reason 不是 COMPLETED（如 REOPENED 缺省）同样阻塞。
  def test_closed_without_completed_reason_blocks
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: nil)
    ])
    assert_equal "blocked", select(data).action
  end

  # 历史 Evidence 不可信登记：只作档案，不改变解锁结论。
  def test_untrusted_evidence_record_does_not_disturb_unlock
    data = snapshot(
      issues: [
        issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
        issue(9, body: evidence(subject: "issue:9"), state: "CLOSED", state_reason: "COMPLETED")
      ],
      source_authors: {"https://github.com/o/r/issues/1#issuecomment-1" => "random-user"}
    )
    assert_equal "claim_issue", select(data).action
  end

  # 历史 Evidence 声称有未实测项：不再读它，不阻塞。
  def test_untested_claims_in_history_do_not_block
    registered = evidence(subject: "issue:9", untested: ["真机 round-trip"])
    data = snapshot(
      issues: [
        issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
        issue(9, body: evidence(subject: "issue:9", untested: ["真机 round-trip"]),
          state: "CLOSED", state_reason: "COMPLETED")
      ],
      source_bodies: {"https://github.com/o/r/issues/1#issuecomment-1" => registered}
    )
    assert_equal "claim_issue", select(data).action
  end

  # 历史 Evidence 的伪造声明（merged_into_main=true）同样不参与判定。
  def test_forged_merged_claim_in_history_is_ignored
    data = snapshot(
      issues: [
        issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
        issue(9, body: evidence(subject: "issue:9", merged: true),
          state: "CLOSED", state_reason: "COMPLETED")
      ]
    )
    assert_equal "claim_issue", select(data).action
  end

  # completed 前置若仍是执行中 status：状态迁移未收口，属矛盾态 invalid_plan
  # （与 Evidence 无关的既有口径，保留）。
  def test_completed_dependency_still_working_status_is_invalid
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: [9]), blocked_by: [9]),
      issue(9, body: "", state: "CLOSED", state_reason: "COMPLETED",
        status: "In progress")
    ])
    assert_equal "invalid_plan", select(data).action
  end

  # gate: 前置声明随 Evidence 废除：残留声明阻塞并提示迁移，不再读登记。
  def test_gate_dependency_is_blocked_pending_removal
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: ["gate:m5"])),
      issue(9, body: "", state: "CLOSED", state_reason: "COMPLETED")
    ])
    action = select(data)
    assert_equal "blocked", action.action
    assert_includes action.excluded.map { |e| e["reason"] }.join("；"), "gate 机制已废除"
  end

  # external: 前置声明在迁移（#315/#332）完成前保持阻塞，不再读 Evidence。
  def test_external_dependency_is_blocked_pending_migration
    data = snapshot(issues: [
      issue(1, body: automation(depends_on: ["external:8"], external: ["8"]))
    ])
    action = select(data)
    assert_equal "blocked", action.action
    reasons = action.excluded.map { |e| e["reason"] }.join("；")
    assert_includes reasons, "external:8"
    assert_includes reasons, "#315/#332"
  end
end
