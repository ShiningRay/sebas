require "spec"
require "json"
require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/dayend_form"
require "../../../src/admin/tui/widget/today_view"
require "../../../src/admin/tui/widget/dayend_dialog"

# Today Tab 六段视图与日终四操作（M7.3-WP4 #432，契约 §3.5）。
# 纯状态层用例：六段顺序与空态、选区、overdue 禁改期、参数形状、表单渲染。
module Sebas
  module Admin
    module TUI
      def self.today_payload(json : String) : TodayData
        TodayData.parse(JSON.parse(json))
      end

      TODAY_JSON = <<-JSON
        {
          "current": [{"id": "c-1", "outcome": "写周报", "state": "active", "due_at": null}],
          "next_fixed": {"id": "f-1", "outcome": "周会", "state": "fixed", "due_at": "2030-01-02T10:00:00+08:00"},
          "tasks": [{"id": "t-1", "outcome": "回信", "state": "pending", "due_at": "2030-01-01T18:00:00+08:00", "prepare_window": "30m"}],
          "projections": [{"commitment_id": "t-1", "planned_window": "due_at=2030-01-01T18:00:00+08:00"}],
          "work_sessions": [],
          "inbox": [{"id": "i-1", "outcome": "待澄清事项", "state": "dormant"}],
          "risks": ["提醒通道：未并入统一 admission"]
        }
        JSON

      EMPTY_JSON = <<-JSON
        {"current": [], "next_fixed": null, "tasks": [], "projections": [],
         "inbox": [], "risks": []}
        JSON

      describe "TodayData（#432）" do
        it "解析六段并给出固定选区顺序（当前→下一固定→今日任务→Inbox）" do
          data = today_payload(TODAY_JSON)
          data.current.map(&.id).should eq(["c-1"])
          data.next_fixed.try(&.id).should eq("f-1")
          data.tasks.map(&.id).should eq(["t-1"])
          data.inbox.map(&.id).should eq(["i-1"])
          data.projections.map(&.commitment_id).should eq(["t-1"])
          data.risks.size.should eq(1)
          data.selectable.map(&.id).should eq(["c-1", "f-1", "t-1", "i-1"])
        end

        it "空 payload 退化成空视图；从未取数时如实显示「尚未取到」" do
          data = TodayData.parse(nil)
          data.selectable.should be_empty
          data.empty?.should be_true

          never = TodayData.new
          never.age_text.should eq("尚未取到")
          never.fresh?(Time.utc, 30.seconds).should be_false
        end

        it "age_text 按秒/分钟分段" do
          now = Time.utc
          data = TodayData.parse(JSON.parse(%({"current": []})), fetched_at: now - 3.seconds)
          data.age_text(now).should contain "秒前"
          older = TodayData.parse(JSON.parse(%({"current": []})), fetched_at: now - 120.seconds)
          older.age_text(now).should contain "分钟前"
          older.fresh?(now, 30.seconds).should be_false
        end
      end

      describe "TodayView 六段渲染（#432）" do
        it "六段按固定顺序出现；空段用固定文案、Inbox 空时整段隐藏" do
          state = ConsoleState.new
          state.today = today_payload(TODAY_JSON)
          text = Widget::TodayView.render(state, 80, 24).map(&.text).join("\n")
          order = ["当前事项", "下一固定承诺", "今日任务", "Projection", "容量与风险", "Inbox"]
            .compact_map { |title| text.index(title) }
          order.size.should eq(6)
          order.should eq(order.sort)

          state.today = today_payload(EMPTY_JSON)
          blank = Widget::TodayView.render(state, 80, 24).map(&.text).join("\n")
          blank.should contain TodayData::NO_CURRENT
          blank.should contain "无下一固定承诺"
          blank.should contain "无容量缺口"
          blank.should_not contain "Inbox" # 空段整段隐藏
        end

        it "选中项带 ▸ 标记" do
          state = ConsoleState.new
          state.today = today_payload(TODAY_JSON)
          state.move_today(2) # t-1
          text = Widget::TodayView.render(state, 80, 24).map(&.text).join("\n")
          text.should contain "▸ 回信"
          state.selected_today_id.should eq("t-1")
        end

        it "overdue 条目照常显示在对应段里" do
          state = ConsoleState.new
          state.today = today_payload(%({"current": [{"id": "o-1", "outcome": "逾期事项", "state": "overdue"}]}))
          text = Widget::TodayView.render(state, 60, 16).map(&.text).join("\n")
          text.should contain "▸ 逾期事项"
        end
      end

      describe "DayEndForm（#432）" do
        it "default 完成；改期在 overdue 上禁用并给出原因" do
          overdue = TodayItem.new("o-1", "逾期事项", "overdue", nil, nil)
          form = DayEndForm.for(overdue)
          form.op.should eq(DayEndOp::Complete)
          form.reschedule_disabled?.should be_true
          form.press('r')
          form.op.should eq(DayEndOp::Complete) # 不切到禁用项
          form.error.try(&.includes?("overdue")).should be_true
        end

        it "改期缺时间 / 格式错都在客户端拒绝" do
          form = DayEndForm.for(TodayItem.new("a-1", "事项", "active", nil, nil))
          form.press('r')
          form.move_focus(1) # 聚焦计划时间
          form.validate.try(&.includes?("RFC3339")).should be_true
          form.insert("明天十点")
          form.validate.try(&.includes?("RFC3339")).should be_true

          valid = DayEndForm.for(TodayItem.new("a-1", "事项", "active", nil, nil))
          valid.press('r')
          valid.move_focus(1)
          valid.insert("2030-01-01T09:00:00+08:00")
          valid.validate.should be_nil
        end

        it "params：完成不带时间，改期带 new_planned_at，原因非空才带" do
          form = DayEndForm.for(TodayItem.new("a-1", "事项", "active", nil, nil))
          params = form.params
          params["id"].as_s.should eq("a-1")
          params["op"].as_s.should eq("complete")
          params.has_key?("new_planned_at").should be_false
          params.has_key?("reason").should be_false

          form.press('r')
          form.move_focus(1)
          form.insert("2030-01-01T09:00:00+08:00")
          form.move_focus(1)
          form.insert("临时有变")
          reschedule = form.params
          reschedule["op"].as_s.should eq("reschedule")
          reschedule["new_planned_at"].as_s.should eq("2030-01-01T09:00:00+08:00")
          reschedule["reason"].as_s.should eq("临时有变")
        end
      end

      describe "DayEndDialog 渲染（#432）" do
        it "四操作行标注选中项与禁用项，错误行仅有错时出现" do
          state = ConsoleState.new
          state.today = today_payload(%({"current": [{"id": "o-1", "outcome": "逾期事项", "state": "overdue"}]}))
          state.begin_dayend.should be_true
          form = state.dayend
          form.should_not be_nil

          body = Widget::DayEndDialog.body_lines(state).join("\n")
          body.should contain "日终四操作"
          body.should contain "对象：▸ 逾期事项（o-1）"
          body.should contain "▸[C]完成"
          body.should contain "[R]改期（禁用）"
          body.should_not contain "错误："

          form.try(&.press('r'))
          with_error = Widget::DayEndDialog.body_lines(state).join("\n")
          with_error.should contain "错误："
          with_error.should contain "overdue"
        end
      end
    end
  end
end
