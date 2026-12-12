# frozen_string_literal: true

# 元数据缺口：无 milestone / 无 Automation 的工作包信号识别，避免调度盲区。
# #331 单源化后「工作包特征」只剩 Automation 块与非 work kind label——
# 正文依赖节启发式删除，正文里的 #N 不再是任何信号。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class MetadataGapsTest < Minitest::Test
  include SnapshotHelpers

  # 有 Automation 的无 milestone 卡（非小修）必须进缺口清单。
  def test_metadata_gaps_records_only_missing_milestone_when_automation_present
    data = snapshot(issues: [
      issue(901, body: automation(order: [4, 1]), milestone: nil)
    ])
    action = select(data)
    gap = action.metadata_gaps.find { |item| item["issue"] == 901 }
    refute_nil gap
    assert_equal ["milestone"], gap["missing"]
  end

  # 独立小修：Task + 无 milestone + work_package + 无原生前置 = 正常形态，不是元数据缺口。
  def test_small_fix_without_milestone_is_not_a_metadata_gap
    data = snapshot(issues: [
      issue(903, body: automation(order: [4, 1]), milestone: nil, type: "Task")
    ])
    action = select(data)
    assert(action.metadata_gaps.none? { |item| item["issue"] == 903 })
  end

  # 有原生前置的无 milestone 卡不是小修（依赖单源 blocked_by），仍要报缺口。
  def test_small_fix_with_dependencies_is_still_a_gap
    data = snapshot(issues: [
      issue(906, body: automation(order: [4, 1]), milestone: nil, type: "Task", blocked_by: [7]),
      issue(7, body: "", state: "OPEN")
    ])
    action = select(data)
    gap = action.metadata_gaps.find { |item| item["issue"] == 906 }
    refute_nil gap
    assert_equal ["milestone"], gap["missing"]
  end

  # 同样无 milestone，但 type 不是 Task 的就不算小修，仍要报缺口。
  def test_milestone_less_feature_is_still_a_gap
    data = snapshot(issues: [
      issue(904, body: automation(order: [4, 1]), milestone: nil, type: "Feature")
    ])
    action = select(data)
    gap = action.metadata_gaps.find { |item| item["issue"] == 904 }
    refute_nil gap
    assert_equal ["milestone"], gap["missing"]
  end

  # 小修不进自动选卡：主线 blocked 时不会拿它补位，只报主线 blocked。
  # 主线这里留一张仍有工作属性的卡（needs:human），否则主线会被判工作卡已清。
  def test_small_fix_is_never_auto_selected
    data = snapshot(
      issues: [
        issue(1, labels: ["needs:human"], body: automation(order: [4, 1])),
        issue(905, body: automation(order: [4, 1]), milestone: nil, type: "Task")
      ],
      milestones: [
        milestone(number: 2, order: "4", track: "main", open_issues: 1),
        milestone(number: 1, order: "4x", track: "parallel", open_issues: 0)
      ]
    )
    action = select(data)
    assert_equal "blocked", action.action
    refute_equal 905, action.issue
  end

  def test_non_work_package_without_milestone_is_not_a_gap
    # 无 Automation、无 kind label 的普通过 issue 不再被当成工作包信号，
    # 不污染缺口清单（正文启发式已随 #331 删除）。
    data = snapshot(issues: [
      issue(902, body: "只是一条建议\n## 前置依赖\nWP1（#3）。\n", milestone: nil)
    ])
    action = select(data)
    assert_empty action.metadata_gaps
  end

  # 缺 Automation 的 milestone 卡（#331）：正文启发式已删，此类卡不再进
  # metadata_gaps——但它们以「缺 Automation 块，元数据未补齐」出现在 excluded，
  # 可见性由 excluded 承载（#313/#315 裁决：正文不可影响调度，信号只认卡面元数据）。
  def test_milestoned_card_without_automation_shows_in_excluded_not_gaps
    data = snapshot(issues: [
      issue(903, body: "", blocked_by: [3])
    ])
    action = select(data)
    assert_equal "blocked", action.action
    row = action.excluded.find { |e| e["issue"] == 903 }
    assert_includes row["reason"], "缺 Automation 块"
    assert_nil action.metadata_gaps.find { |item| item["issue"] == 903 }
  end

  def test_milestoned_tracking_card_is_not_a_gap
    # tracking 卡（kind label）不缺任何元数据，只是不参与调度。
    data = snapshot(issues: [
      issue(904, labels: ["kind:tracking"], body: automation(order: [4, 0]), blocked_by: [])
    ])
    action = select(data)
    assert_empty action.metadata_gaps.select { |g| g["issue"] == 904 }
  end

  def test_design_card_is_not_a_gap_even_without_milestone
    # design 卡归 Scribe，不进 Implementer 的缺口提示。
    data = snapshot(issues: [
      issue(905, labels: ["kind:design"], body: automation(order: [4, 0]), milestone: nil)
    ])
    action = select(data)
    assert_empty action.metadata_gaps.select { |g| g["issue"] == 905 }
  end

  def test_card_in_other_milestone_is_not_a_gap
    # 挂到别的 milestone 的卡不归本 active 主线调度，不能算缺口。
    data = snapshot(
      issues: [issue(906, body: automation(order: [4, 1]), milestone: 1)],
      milestones: [
        milestone(number: 2, order: "4", track: "main", open_issues: 1),
        milestone(number: 1, order: "4x", track: "parallel", open_issues: 1)
      ]
    )
    action = select(data)
    assert_empty action.metadata_gaps.select { |g| g["issue"] == 906 }
  end

  def test_metadata_gaps_absent_when_claimable_card_exists
    data = snapshot(issues: [
      issue(1, body: automation(order: [4, 1]), blocked_by: []),
      issue(900, body: automation(order: [4, 2]), milestone: nil, type: "Feature")
    ])
    action = select(data)
    assert_equal "claim_issue", action.action
    # 有可认领卡时不返回 blocked，因此不产出 gaps（保持输出精简）。
    assert_empty action.metadata_gaps
  end
end
