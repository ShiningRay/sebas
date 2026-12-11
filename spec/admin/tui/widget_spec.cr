require "spec"
require "../../../src/admin/tui/widget/box"
require "../../../src/admin/tui/widget/text"
require "../../../src/admin/tui/widget/layout"
require "../../../src/admin/tui/widget/session_list"
require "../../../src/admin/tui/widget/transcript"
require "../../../src/admin/tui/widget/input_box"
require "../../../src/admin/tui/widget/status_bar"
require "../../../src/admin/tui/widget/tab_bar"
require "../../../src/admin/tui/widget/approval_card"
require "../../../src/admin/tui/widget/composer"
require "../../../src/admin/tui/render"

private def widget_state : Sebas::Admin::TUI::ConsoleState
  state = Sebas::Admin::TUI::ConsoleState.new
  state.sessions = [
    Sebas::Admin::TUI::SessionEntry.new(session_key: "main/local/operator", label: "operator",
      kind: "user", status: "active", last_active_at: "2026-12-06T00:00:00Z"),
    Sebas::Admin::TUI::SessionEntry.new(session_key: "main/email/p1", label: "p1",
      kind: "user", status: "dormant", last_active_at: "2026-12-05T00:00:00Z"),
  ]
  state.select("main/local/operator")
  state
end

describe "TUI widget 层（M7.8-WP2 #581）" do
  describe "Text" do
    it "按字素簇计宽、截断补省略号、右补齐" do
      text = Sebas::Admin::TUI::Widget::Text
      text.display_width("中文ab").should eq(6)
      text.truncate("中文中文中文", 6).should eq("中文…")
      text.pad("中文", 6).should eq("中文  ")
      text.fit("abcd", 3).text.should eq("ab…")
      text.wrap("中文中文中文", 4).should eq(["中文", "中文", "中文"])
    end

    it "宽字素跨列时不会被切开：truncate 只落整簇" do
      text = Sebas::Admin::TUI::Widget::Text
      # 3 列放不下一个字宽 2 的簇 + 省略号（1 列），只能留一个簇
      truncated = text.truncate("👍👍👍", 3)
      text.display_width(truncated).should be <= 3
      truncated.should eq("👍…")
    end
  end

  describe "Grid" do
    it "定宽写格：宽字素占两格，右邻为空串，越界丢弃" do
      grid = Sebas::Admin::TUI::Widget::Grid.new(6, 2)
      grid.put(0, 0, "中文").should eq(4)
      grid.put(0, 0, "abcdefgh")
      grid.lines[0].should eq("abcdef")
      grid.lines[1].should eq("      ")
    end

    it "边框压在宽字素上时抹掉其左半，不留半个汉字" do
      grid = Sebas::Admin::TUI::Widget::Grid.new(4, 1)
      grid.put(0, 0, "中文")
      grid.border(0, 0, 4, 2)
      grid.lines[0].should eq("┌──┐")
    end

    it "语义色区间按连续同色压成 span" do
      grid = Sebas::Admin::TUI::Widget::Grid.new(4, 1)
      grid.put(0, 0, "ab", Sebas::Admin::TUI::Backdrop::Tone::Border)
      grid.put(2, 0, "cd")
      line = grid.rich_lines[0]
      line.spans.size.should eq(1)
      line.spans[0].tone.should eq(Sebas::Admin::TUI::Backdrop::Tone::Border)
      line.spans[0].start.should eq(0)
      line.spans[0].stop.should eq(2)
    end
  end

  describe "Layout" do
    it "左栏自适应：窄终端收窄、宽终端放宽，三段宽度严格等于总宽" do
      layout = Sebas::Admin::TUI::Widget::Layout
      [44, 60, 80, 120, 200].each do |total|
        sidebar = layout.sidebar_width(total, false)
        sidebar.should be >= ::Sebas::Admin::TUI::Widget::Layout::SIDEBAR_MIN
        sidebar.should be <= ::Sebas::Admin::TUI::Widget::Layout::SIDEBAR_MAX
        (sidebar + 1 + layout.main_width(total, sidebar)).should eq(total)
      end
      layout.sidebar_width(80, true).should eq(0)
    end

    it "过窄判定与最小可用宽度" do
      layout = Sebas::Admin::TUI::Widget::Layout
      ::Sebas::Admin::TUI::Widget::Layout::MIN_USABLE_WIDTH.should eq(::Sebas::Admin::TUI::Widget::Layout::SIDEBAR_MIN + 1 + ::Sebas::Admin::TUI::Widget::Layout::MAIN_MIN)
      layout.cramped?(::Sebas::Admin::TUI::Widget::Layout::MIN_USABLE_WIDTH - 1).should be_true
      layout.cramped?(::Sebas::Admin::TUI::Widget::Layout::MIN_USABLE_WIDTH).should be_false
    end

    it "行数分配：正文 = 总高 - 帧首两行（标题+Tab 栏）- 输入框 - 状态行" do
      ::Sebas::Admin::TUI::Widget::Layout::HEADER_HEIGHT.should eq(2)
      ::Sebas::Admin::TUI::Widget::Layout.body_height(24).should eq(24 - 2 -
                                                                    ::Sebas::Admin::TUI::Widget::Layout::INPUT_HEIGHT - 1)
    end
  end

  describe "SessionList / Transcript / InputBox / StatusBar" do
    it "左栏分区标题、选中标记与 dormant 后缀" do
      rows = Sebas::Admin::TUI::Widget::SessionList.render(widget_state, 24, 10)
      text = rows.map(&.text).join("\n")
      text.should contain "Sessions"
      text.should contain "▸operator"
      text.should contain "p1 (dormant)"
    end

    it "对话流折行后按视口裁切，滚动为 0 时贴底" do
      state = widget_state
      state.load_history([
        Sebas::Admin::TUI::TranscriptEntry.new(cursor: 1_i64, role: "user", content: "你好"),
        Sebas::Admin::TUI::TranscriptEntry.new(cursor: 2_i64, role: "agent", content: "收到"),
      ])
      rows = Sebas::Admin::TUI::Widget::Transcript.render(state, 40, 8)
      text = rows.map(&.text).join("\n")
      text.should contain "[user] 你好"
      text.should contain "[agent] 收到"
    end

    it "图标横幅随只读语义走 Readonly 色" do
      state = widget_state
      state.select("main/email/p1")
      rows = Sebas::Admin::TUI::Widget::Transcript.render(state, 60, 10)
      rows.first.tone_at(0).should eq(Sebas::Admin::TUI::Backdrop::Tone::Border)
      rows[1].tone_at(1).should eq(Sebas::Admin::TUI::Backdrop::Tone::Readonly)
    end

    it "输入框恒三行：分隔线 / 输入行 / 提示行" do
      state = widget_state
      # 只有 local:tui 会话可写，别的情况下提示行走只读文案
      state.sessions = [
        Sebas::Admin::TUI::SessionEntry.new(session_key: "agent:main:local:tui:operator",
          label: "operator", kind: "user", status: "active", last_active_at: "2026-12-06T00:00:00Z"),
      ]
      state.select("agent:main:local:tui:operator")
      rows = Sebas::Admin::TUI::Widget::InputBox.render(state, 40)
      rows.size.should eq(Sebas::Admin::TUI::Widget::InputBox::HEIGHT)
      rows[0].text.should eq("─" * 40)
      rows[2].text.should contain "Enter 发送"
    end

    it "状态行空消息显示「就绪」，失败消息走错误色" do
      status = Sebas::Admin::TUI::Widget::StatusBar
      state = widget_state
      status.render(state, 40).text.strip.should eq("就绪")
      status.error?("发送失败").should be_true
      status.error?("就绪").should be_false
    end
  end

  describe "TabBar 留位" do
    it "未实现时不占行高（默认空数组）" do
      rows = Sebas::Admin::TUI::Widget::TabBar.render([] of Sebas::Admin::TUI::Widget::TabBar::Item, 40)
      rows.should be_empty
    end

    it "有内容时渲染一行并与分区顺序一致" do
      items = Sebas::Admin::TUI::Widget::TabBar::SECTIONS.map do |label|
        Sebas::Admin::TUI::Widget::TabBar::Item.new(label: label)
      end
      rows = Sebas::Admin::TUI::Widget::TabBar.render(items, 80)
      rows.size.should eq(Sebas::Admin::TUI::Widget::TabBar::HEIGHT)
      rows[0].text.should contain "agent"
      rows[0].text.should contain "metrics"
    end
  end

  describe "ApprovalDialog" do
    it "卡片宽度受 MAX_WIDTH 约束、正文行数决定高度" do
      state = widget_state
      card = Sebas::Admin::TUI::ApprovalCard.new(id: "a1", tool: "memory.save",
        args: "{}", run_id: "r1", deadline: "2026-12-07T12:00:00Z")
      width, height = Sebas::Admin::TUI::Widget::ApprovalDialog.box_size(state, card, 200)
      width.should eq(Sebas::Admin::TUI::Widget::ApprovalDialog::MAX_WIDTH)
      height.should eq(Sebas::Admin::TUI::Widget::ApprovalDialog.body_lines(state, card).size + 2)
      narrow, _ = Sebas::Admin::TUI::Widget::ApprovalDialog.box_size(state, card, 20)
      narrow.should eq(20)
    end
  end

  describe "Composer" do
    it "整帧行数等于高度、每行宽度等于宽度" do
      [[80, 16], [120, 20], [48, 12]].each do |(width, height)|
        rows = Sebas::Admin::TUI::Widget::Composer.compose(widget_state, width, height)
        rows.size.should eq(height)
        rows.each do |row|
          Sebas::Admin::TUI::Render.display_width(row.text).should eq(width)
        end
      end
    end

    it "过窄时不画残缺布局，只给一行提示且帧高不变" do
      rows = Sebas::Admin::TUI::Widget::Composer.compose(widget_state, 40, 10)
      rows.size.should eq(10)
      rows[0].text.should contain "终端过窄"
      rows[0].tone_at(0).should eq(Sebas::Admin::TUI::Backdrop::Tone::Error)
    end

    it "审批弹层压在正文区内，不盖输入行与状态行" do
      state = widget_state
      state.approvals = [Sebas::Admin::TUI::ApprovalCard.new(id: "a1", tool: "memory.save",
        args: "{}", run_id: "r1", deadline: "2026-12-07T12:00:00Z")]
      rows = Sebas::Admin::TUI::Widget::Composer.compose(state, 80, 16)
      rows.size.should eq(16)
      rows[12].text.should eq("─" * 80)
      rows[15].text.strip.should eq("就绪")
      joined = rows.map(&.text).join("\n")
      joined.should contain "审批请求 1/1"
      joined.should contain "工具：memory.save"
    end

    it "摘要展示不全（deny_only）时卡片收起批准入口，只留拒绝" do
      state = widget_state
      state.approvals = [Sebas::Admin::TUI::ApprovalCard.new(id: "a2", tool: "command.exec",
        args: %({"command": "echo hi"}), run_id: "r2", deadline: "2026-12-07T12:00:00Z",
        approve_allowed: false)]
      card = state.pending_approval.should_not be_nil
      lines = Sebas::Admin::TUI::Widget::ApprovalDialog.body_lines(state, card)
      lines.last.should contain "仅可拒绝"
      Sebas::Admin::TUI::Widget::ApprovalDialog.buttons_for(card).map(&.last).should_not contain :approve
      text_card = Sebas::Admin::TUI::ApprovalCard.new(id: "a3", tool: "memory.save",
        args: "{}", run_id: "r3", deadline: "2026-12-07T12:00:00Z")
      Sebas::Admin::TUI::Widget::ApprovalDialog.buttons_for(text_card).map(&.last).should contain :approve
      # 真实矩形 + 真实提示行：点「n 拒绝」命中 :deny，点原本批准位不再命中 :approve
      rect = Sebas::Admin::TUI::Widget::ApprovalDialog.rect(state, card, 80, 16, 0, 80)
      left, top, _width, height = rect
      hint_row = top + height - 2
      label = Sebas::Admin::TUI::Widget::ApprovalDialog.body_lines(state, card).last
      deny_column = left + 1 + Sebas::Admin::TUI::Widget::ApprovalDialog::PADDING + label.index!("n 拒绝")
      Sebas::Admin::TUI::Widget::ApprovalDialog.hit(state, card, rect, deny_column, hint_row).should eq(:deny)
      approve_slot = {0, 0, 80, 16}
      Sebas::Admin::TUI::Widget::ApprovalDialog.hit(state, card, approve_slot,
        left + 1 + Sebas::Admin::TUI::Widget::ApprovalDialog::PADDING, hint_row).should_not eq(:approve)
    end
  end

  describe "Palette / Theme" do
    it "关色返回 nil（调用方据此不发 SGR），开色给 ansi256" do
      palette = Sebas::Admin::TUI::Backdrop::Palette
      palette.color(Sebas::Admin::TUI::Backdrop::Tone::Border, false).should be_nil
      palette.color(Sebas::Admin::TUI::Backdrop::Tone::Border, true).should_not be_nil
    end

    it "非终端与 TERM=dumb 一律关色" do
      theme = Sebas::Admin::TUI::Backdrop::Theme
      theme.colors?(false, "xterm-256color").should be_false
      theme.colors?(true, "dumb").should be_false
      theme.colors?(true, nil).should be_false
      theme.colors?(true, "xterm-256color").should be_true
    end
  end
end
