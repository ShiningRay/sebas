require "spec"
require "../../../src/admin/tui/widget/chrome"
require "../../../src/admin/tui/render"

private def chrome_state : Sebas::Admin::TUI::ConsoleState
  state = Sebas::Admin::TUI::ConsoleState.new
  state.sessions = [
    Sebas::Admin::TUI::SessionEntry.new(session_key: "agent:main:local:tui:operator", label: "main",
      kind: "user", status: "active", last_active_at: "2026-12-07T00:00:00Z"),
  ]
  state.select("agent:main:local:tui:operator")
  state
end

private def chrome_processes : Array(Sebas::Admin::TUI::Widget::Chrome::ProcessRow)
  [
    Sebas::Admin::TUI::Widget::Chrome::ProcessRow.new(source: "[plugin]", name: "runner", owner: "main", elapsed: "3s"),
    Sebas::Admin::TUI::Widget::Chrome::ProcessRow.new(source: "[exec]", name: "crystal", owner: "coder", elapsed: "12s"),
  ]
end

describe "TUI 承载性骨架（M7.8-WP5 #584）" do
  describe "尺寸" do
    it "整帧行数等于高度、每行宽度等于宽度" do
      [[100, 24], [120, 20], [80, 16]].each do |(width, height)|
        rows = Sebas::Admin::TUI::Widget::Chrome.compose(chrome_state, width, height,
          ["Agent", "Today", "Commitments"], 0, chrome_processes, false)
        rows.size.should eq(height)
        rows.each do |row|
          Sebas::Admin::TUI::Render.display_width(row.text).should eq(width)
        end
      end
    end

    it "最小承载宽度由左栏最窄 + 分栏线 + Tab 条最窄构成" do
      chrome = Sebas::Admin::TUI::Widget::Chrome
      chrome.min_composite_width.should eq(
        Sebas::Admin::TUI::Widget::Layout::SIDEBAR_MIN + 1 + Sebas::Admin::TUI::Widget::Chrome::TAB_STRIP_MIN)
      chrome.min_composite_width.should eq(48)
      chrome.min_composite_width.should be > Sebas::Admin::TUI::Widget::Layout::MIN_USABLE_WIDTH
    end

    it "低于承载宽度时只给一行提示，不画残缺分区" do
      chrome = Sebas::Admin::TUI::Widget::Chrome
      rows = chrome.compose(chrome_state, chrome.min_composite_width - 1, 12,
        ["Agent", "Today", "Commitments"], 0, chrome_processes, true)
      rows.size.should eq(12)
      rows[0].text.should contain "需 ≥48 列"
      rows[0].tone_at(0).should eq(Sebas::Admin::TUI::Backdrop::Tone::Error)
      rows.map(&.text).join("\n").should_not contain "Processes"
    end
  end

  describe "三类布局同屏" do
    it "三 Tab 全在一行内，激活项带标记" do
      rows = Sebas::Admin::TUI::Widget::Chrome.compose(chrome_state, 100, 24,
        ["Agent", "Today", "Commitments"], 1, chrome_processes, false)
      tab_row = rows[1].text
      tab_row.should contain "Agent"
      tab_row.should contain "Today"
      tab_row.should contain "Commitments"
      tab_row.should contain "▸Today"
    end

    it "指标栏固定区段在输入框上方，缺数据显示 n/a" do
      rows = Sebas::Admin::TUI::Widget::Chrome.compose(chrome_state, 100, 24,
        ["Agent", "Today", "Commitments"], 0, chrome_processes, false)
      metrics = rows[19].text
      metrics.should contain "ctx n/a"
      metrics.should contain "ttft n/a"
      metrics.should contain "tok/s n/a"
      metrics.should contain "cache n/a"
      rows[20].text.should eq("─" * 100)
    end

    it "进程分区折叠时只有计数，展开时逐行列出" do
      chrome = Sebas::Admin::TUI::Widget::Chrome
      folded = chrome.compose(chrome_state, 100, 24, ["Agent", "Today", "Commitments"], 0, chrome_processes, false)
      joined_folded = folded.map(&.text).join("\n")
      joined_folded.should contain "▸ Processes (2)"
      joined_folded.should_not contain "[plugin] runner"

      opened = chrome.compose(chrome_state, 100, 24, ["Agent", "Today", "Commitments"], 0, chrome_processes, true)
      joined_opened = opened.map(&.text).join("\n")
      joined_opened.should contain "▾ Processes (2)"
      joined_opened.should contain "[plugin] runner main 3s"
      joined_opened.should contain "[exec] crystal coder 12s"
    end

    it "进程分区与左栏会话列表共用左栏宽度、互不越界" do
      rows = Sebas::Admin::TUI::Widget::Chrome.compose(chrome_state, 100, 24,
        ["Agent", "Today", "Commitments"], 0, chrome_processes, true)
      sidebar = Sebas::Admin::TUI::Widget::Layout.sidebar_width(100, false)
      rows[16].text[0, sidebar].should contain "Processes"
      rows[17].text[0, sidebar].should contain "[plugin]"
      rows[17].text[sidebar].to_s.should eq("│")
    end
  end
end
