require "spec"
require "json"
require "../../../src/admin/tui/app"
require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/commitments_data"
require "../../../src/admin/tui/widget/commitments_view"

# Commitments Tab 的离线用例（M7.3-WP5 #433）：解析、排序、过滤映射、选区、
# 窗口与两屏渲染。端到端（真 gateway + IPC）见 commitments_flow_spec.cr。
def commitments_payload(rows : Array(JSON::Any)) : JSON::Any
  JSON.parse({"commitments" => rows}.to_json)
end

def commitment_row(id : String, outcome : String, state : String,
                   due_at : String? = nil, next_wake_at : String? = nil) : JSON::Any
  JSON.parse({
    id: id, outcome: outcome, state: state, owner: "user", source: "conversation",
    due_at: due_at, next_wake_at: next_wake_at, paused: false,
    followup_policy: "每天跟进", completion_condition: "对方回复", prepare_window: "PT30M",
    plan_version: 1, updated_at: "2026-12-07T08:00:00Z",
  }.to_json)
end

def state_with(rows : Array(JSON::Any)) : ::Sebas::Admin::TUI::ConsoleState
  state = ::Sebas::Admin::TUI::ConsoleState.new
  state.commitments = ::Sebas::Admin::TUI::CommitmentsData.parse(commitments_payload(rows))
  state
end

def lines_text(lines : Array(::Sebas::Admin::TUI::Backdrop::Line)) : String
  lines.map(&.text).join("\n")
end

module Sebas
  describe "TUI Commitments Tab（M7.3-WP5 #433）" do
    it "投影写路径未验证时在列表顶部给出「实验/未验证」标注（#637）" do
      state = state_with([commitment_row("c-active", "写设计稿", "active")])
      state.projection_annotation = "实验/未验证（无 L4 真机证据）"
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20))
      text.should contain "投影写入：实验/未验证"
      # 清楚之后不再出现（真机验证后标注应消失）
      state.projection_annotation = nil
      lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20)).should_not contain "投影写入"
    end

    it "列表按严重度排序：逾期 → 风险 → 立即可做 → 进行中，同级按时间" do
      data = ::Sebas::Admin::TUI::CommitmentsData.parse(commitments_payload([
        commitment_row("c-dormant", "明年搬家", "dormant", next_wake_at: "2027-03-01T09:00:00Z"),
        commitment_row("c-active", "写设计稿", "active", due_at: "2026-12-09T09:00:00Z"),
        commitment_row("c-overdue", "回复 Bob", "overdue", due_at: "2026-11-28T09:00:00Z"),
        commitment_row("c-ready", "Review PR", "ready", due_at: "2026-12-08T09:00:00Z"),
        commitment_row("c-risk", "季度复盘", "at_risk", due_at: "2026-12-31T09:00:00Z"),
      ]))
      data.items.map(&.id).should eq(%w[c-overdue c-risk c-ready c-active c-dormant])
    end

    it "徽标与时间列：waiting_condition 显示为 waiting，due 优先于 next_check" do
      data = ::Sebas::Admin::TUI::CommitmentsData.parse(commitments_payload([
        commitment_row("c1", "等对方回复", "waiting_condition", next_wake_at: "2026-12-10T09:00:00Z"),
        commitment_row("c2", "无时间条目", "dormant"),
      ]))
      waiting = data.items.find! { |candidate| candidate.id == "c1" }
      plain = data.items.find! { |candidate| candidate.id == "c2" }
      ::Sebas::Admin::TUI::CommitmentsData.badge(waiting.state).should eq("waiting")
      ::Sebas::Admin::TUI::CommitmentsData.time_label(waiting).should start_with("next_check ")
      ::Sebas::Admin::TUI::CommitmentsData.time_label(plain).should eq("无时间")
    end

    it "过滤栏六项：waiting 映射 waiting_condition，未匹配项回落到全量" do
      data = ::Sebas::Admin::TUI::CommitmentsData.parse(commitments_payload([
        commitment_row("c1", "等条件", "waiting_condition"),
        commitment_row("c2", "进行中", "active"),
        commitment_row("c3", "逾期", "overdue"),
      ]))
      ::Sebas::Admin::TUI::CommitmentsData::FILTERS.size.should eq(6)
      data.filtered("waiting").map(&.id).should eq(["c1"])
      data.filtered("overdue").map(&.id).should eq(["c3"])
      data.filtered("all").size.should eq(3)
      data.filtered("nonsense").size.should eq(3)
    end

    it "选区：↑↓ 夹在边界内；换过滤后光标回到顶部" do
      state = state_with([
        commitment_row("c1", "甲", "active"),
        commitment_row("c2", "乙", "dormant"),
      ])
      (state.selected_commitment || raise "选区为空").id.should eq("c1")
      state.move_commitment(5)
      state.commitments_cursor.should eq(1)
      state.move_commitment(-5)
      state.commitments_cursor.should eq(0)

      state.open_filter
      state.filter_editing?.should be_true
      state.move_filter(3) # 预览项移动，但不改已应用的过滤
      state.commitment_filter.should eq("all")
      state.commitments_cursor.should eq(0)
      state.cancel_filter
      state.filter_editing?.should be_false
      state.filter_preview.should eq("all")

      state.open_filter
      state.move_filter(2)
      state.apply_filter
      state.commitment_filter.should eq("waiting")
      state.filter_editing?.should be_false
    end

    it "列表屏：空列表给出「暂无承诺」，有数据时显示计数、徽标与时间列" do
      empty = ::Sebas::Admin::TUI::ConsoleState.new
      empty.commitments = ::Sebas::Admin::TUI::CommitmentsData.parse(commitments_payload([] of JSON::Any))
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(empty, 100, 20))
      text.should contain("Commitments · 全部（0）")
      text.should contain("暂无承诺")
      text.should contain("[/] 过滤")

      state = state_with([
        commitment_row("c1", "回复 Bob", "overdue", due_at: "2026-11-28T09:00:00Z"),
        commitment_row("c2", "写设计稿", "active", due_at: "2026-12-09T09:00:00Z"),
      ])
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20))
      text.should contain("Commitments · 全部（2）")
      text.should contain("[overdue] 回复 Bob")
      text.should contain("[active] 写设计稿")
      text.should contain("due ")
      text.should contain("[Enter] 查看详情")
    end

    it "过滤栏编辑态：高亮当前预览项并给出键位提示" do
      state = state_with([commitment_row("c1", "甲", "active")])
      state.open_filter
      state.move_filter(1)
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20))
      text.should contain("▸[active]")
      text.should contain("←→ 选择 · Enter 应用 · Esc 取消")
      text.should contain("Commitments · active（1/1）")
    end

    it "过滤后为空：文案指明「没有匹配的承诺」，不假装列表还没加载" do
      state = state_with([commitment_row("c1", "甲", "active")])
      state.open_filter
      state.move_filter(5) # overdue 分组
      state.apply_filter
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20))
      text.should contain("没有匹配的承诺")
      text.should_not contain("尚未取到承诺数据")
    end

    it "详情屏：头部、跟进依据、最近检查/投递、WorkSession 与 Session 关联说明" do
      state = state_with([commitment_row("c1", "回复 Bob", "overdue", due_at: "2026-11-28T09:00:00Z")])
      item = state.selected_commitment || raise "选区为空"
      state.open_commitment(::Sebas::Admin::TUI::CommitmentDetail.new(
        item: item,
        checkpoints: [::Sebas::Admin::TUI::CheckpointItem.new(
          id: "chk1", reason: "跟进到期", result: "未回复", next_action: "明日再催",
          evaluated_at: "2026-12-07T01:00:00Z")],
        deliveries: [::Sebas::Admin::TUI::DeliveryItem.new(
          id: "dlv1", channel: "tui", state: "delivered", trigger_reason: "due", sent_at: "2026-12-07T02:00:00Z")],
        work_sessions: [] of ::Sebas::Admin::TUI::WorkSessionLink,
      ))
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 110, 30))
      text.should contain("承诺详情 · [overdue] 回复 Bob")
      text.should contain("跟进依据（followup_policy）：")
      text.should contain("每天跟进")
      text.should contain("最近 Checkpoint：")
      text.should contain("2026-12-07T01:00:00Z · 未回复")
      text.should contain("最近 Delivery：")
      text.should contain("tui/delivered")
      text.should contain("关联 WorkSession：")
      text.should contain("无（M7 首版 WorkSession 投影恒空）")
      text.should contain("关联 Session：未关联")
      text.should contain("[Esc] 返回列表")

      state.close_commitment
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 20))
      text.should contain("Commitments · 全部（1）")
    end

    it "详情屏空集：Checkpoint / Delivery 都显示「无」而不是空白" do
      state = state_with([commitment_row("c1", "甲", "active")])
      item = state.selected_commitment || raise "选区为空"
      state.open_commitment(::Sebas::Admin::TUI::CommitmentDetail.new(
        item: item, checkpoints: [] of ::Sebas::Admin::TUI::CheckpointItem,
        deliveries: [] of ::Sebas::Admin::TUI::DeliveryItem,
        work_sessions: [] of ::Sebas::Admin::TUI::WorkSessionLink,
      ))
      text = lines_text(::Sebas::Admin::TUI::Widget::CommitmentsView.render(state, 100, 26))
      text.should contain("最近 Checkpoint：")
      text.should contain("最近 Delivery：")
      text.should contain("   无")
    end
  end
end
