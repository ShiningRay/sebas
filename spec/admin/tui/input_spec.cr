require "spec"
require "../../../src/admin/tui/backdrop/screen_factory"
require "../../../src/admin/tui/app"
require "../../../src/admin/tui/render"

# M7.8-WP4 #583：输入层（括号粘贴 / SGR 鼠标 / 完整键位表）。
#
# 只验证「字节 ↔ 语义事件 ↔ 状态/命中」这三段，不启动真实终端：
# 真实终端路径由 `tools/tui_input_e2e.cr`（PTY + `Termisu::Testing::Terminal`）
# 单独跑，不进三平台 spec 矩阵。
private def wp4_paste(bytes : String) : Array(Sebas::Admin::TUI::Backdrop::InputEvent)
  decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
  decoder.feed(bytes)
end

private def wp4_state : Sebas::Admin::TUI::ConsoleState
  state = Sebas::Admin::TUI::ConsoleState.new
  state.sessions = [
    Sebas::Admin::TUI::SessionEntry.new(session_key: "agent:main:local:tui:operator",
      label: "operator", kind: "user", status: "active", last_active_at: "2026-12-07T00:00:00Z"),
    Sebas::Admin::TUI::SessionEntry.new(session_key: "agent:main:acc1:email:p1",
      label: "p1", kind: "user", status: "dormant", last_active_at: "2026-12-06T00:00:00Z"),
  ]
  state.select("agent:main:local:tui:operator")
  state
end

module Sebas
  describe "TUI 输入层（M7.8-WP4 #583）" do
    describe "括号粘贴" do
      it "整段多行粘贴解成一个 PasteEvent，不拆成逐行 Enter" do
        events = wp4_paste("\e[200~第一行\n第二行\e[201~")
        events.size.should eq(1)
        paste = events.first.as(::Sebas::Admin::TUI::Backdrop::PasteEvent)
        paste.text.should eq("第一行\n第二行")
      end

      it "末尾标记未到时等待后续字节，补齐后仍是一个事件" do
        decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
        decoder.feed("\e[200~半截").should be_empty
        events = decoder.feed("粘贴\e[201~")
        events.size.should eq(1)
        events.first.as(::Sebas::Admin::TUI::Backdrop::PasteEvent).text.should eq("半截粘贴")
      end

      it "粘贴后紧跟的按键不受影响" do
        events = wp4_paste("\e[200~a\nb\e[201~\r")
        events.size.should eq(2)
        events[0].as(::Sebas::Admin::TUI::Backdrop::PasteEvent).text.should eq("a\nb")
        events[1].as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key
          .should eq(::Sebas::Admin::TUI::Backdrop::Key::Enter)
      end

      it "多行粘贴整体进输入框且不触发发送" do
        state = wp4_state
        paste = wp4_paste("\e[200~line1\r\nline2\e[201~").first
          .as(::Sebas::Admin::TUI::Backdrop::PasteEvent)
        state.insert_text(::Sebas::Admin::TUI::App.sanitize_paste(paste.text))
        state.input.should eq("line1\nline2")
        state.entries.should be_empty
        state.caret.should eq(state.input.size)
      end

      it "粘贴清洗：CRLF 归一成 LF，其余控制字符丢弃" do
        ::Sebas::Admin::TUI::App.sanitize_paste("a\r\nb\rc\td\u0007e")
          .should eq("a\nb\nc\td" + "e")
      end
    end

    describe "鼠标（SGR 1006）" do
      it "左键/滚轮/拖动按位解析，坐标换算成 0 基" do
        events = wp4_paste("\e[<0;5;3M\e[<64;10;4M\e[<65;10;4M\e[<32;7;2M")
        events.size.should eq(4)
        click = events[0].as(::Sebas::Admin::TUI::Backdrop::MouseEvent)
        click.button.should eq(::Sebas::Admin::TUI::Backdrop::MouseButton::Left)
        click.column.should eq(4)
        click.row.should eq(2)
        events[1].as(::Sebas::Admin::TUI::Backdrop::MouseEvent).button
          .should eq(::Sebas::Admin::TUI::Backdrop::MouseButton::WheelUp)
        events[2].as(::Sebas::Admin::TUI::Backdrop::MouseEvent).button
          .should eq(::Sebas::Admin::TUI::Backdrop::MouseButton::WheelDown)
        drag = events[3].as(::Sebas::Admin::TUI::Backdrop::MouseEvent)
        drag.button.should eq(::Sebas::Admin::TUI::Backdrop::MouseButton::Left)
        drag.motion.should be_true
      end

      it "松开（小写 m）不产生点击" do
        event = wp4_paste("\e[<0;5;3m").first
          .as(::Sebas::Admin::TUI::Backdrop::MouseEvent)
        event.button.should eq(::Sebas::Admin::TUI::Backdrop::MouseButton::Release)
      end

      it "左栏点击命中会话条目，点分区标题不选" do
        state = wp4_state
        slots = ::Sebas::Admin::TUI::Widget::SessionList.slots(state, 30, 10)
        target = slots.find { |slot| slot.entry.try(&.label) == "p1" }
        target = target.should_not be_nil
        entry = target.entry.should_not be_nil
        state.select(entry.session_key).should be_true
        state.selected_key.should eq("agent:main:acc1:email:p1")

        banner = slots.find(&.line.text.includes?("Sessions"))
        banner.should_not be_nil
        banner.try(&.entry).should be_nil
      end
    end

    describe "审批卡命中" do
      it "点 y 批准所在列返回 approve，点卡片外返回 nil" do
        state = wp4_state
        state.approvals = [::Sebas::Admin::TUI::ApprovalCard.new(id: "a1", tool: "memory.save",
          args: "{}", run_id: "r1", deadline: "2026-12-07T12:00:00Z")]
        card = state.pending_approval.should_not be_nil
        total_width, total_height, sidebar, main, _body =
          ::Sebas::Admin::TUI::Render.geometry(80, 20, false)
        rect = ::Sebas::Admin::TUI::Widget::ApprovalDialog.rect(state, card, total_width,
          total_height, sidebar, main)
        left, top, _width, height = rect
        prompt = ::Sebas::Admin::TUI::Widget::ApprovalDialog.body_lines(state, card).last
        offset = prompt.index("y 批准").should_not be_nil
        column = left + 1 + ::Sebas::Admin::TUI::Widget::ApprovalDialog::PADDING + offset
        row = top + height - 2
        ::Sebas::Admin::TUI::Widget::ApprovalDialog.hit(state, card, rect, column, row)
          .should eq(:approve)
        ::Sebas::Admin::TUI::Widget::ApprovalDialog.hit(state, card, rect, 0, 0).should be_nil
      end
    end

    describe "键位表" do
      it "xterm 修饰键序列解成 Ctrl 组合而非普通方向键" do
        event = wp4_paste("\e[1;5A").first
          .as(::Sebas::Admin::TUI::Backdrop::KeyEvent)
        event.key.should eq(::Sebas::Admin::TUI::Backdrop::Key::Up)
        event.modifiers.ctrl?.should be_true
      end

      it "Alt+字符走 ESC 前缀，不与 Escape 混淆" do
        events = wp4_paste("\ea")
        event = events.first.as(::Sebas::Admin::TUI::Backdrop::KeyEvent)
        event.char.should eq('a')
        event.modifiers.alt?.should be_true
        wp4_paste("\e").first.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key
          .should eq(::Sebas::Admin::TUI::Backdrop::Key::Escape)
      end

      it "kitty 序列不误判为已知键，且不吞掉后续按键" do
        events = wp4_paste("\e[99;5u\r")
        events.size.should eq(2)
        events[0].as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key
          .should eq(::Sebas::Admin::TUI::Backdrop::Key::Unknown)
        events[1].as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key
          .should eq(::Sebas::Admin::TUI::Backdrop::Key::Enter)
      end

      it "既有键位语义不变：Tab/Ctrl-E/方向/翻页" do
        keys = wp4_paste("\t\e[A\e[5~\u0005").map do |event|
          event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key
        end
        keys.should eq([
          ::Sebas::Admin::TUI::Backdrop::Key::Tab,
          ::Sebas::Admin::TUI::Backdrop::Key::Up,
          ::Sebas::Admin::TUI::Backdrop::Key::PageUp,
          ::Sebas::Admin::TUI::Backdrop::Key::CtrlE,
        ])
      end

      it "滚轮滚动方向与 PageUp/PageDown 一致" do
        state = wp4_state
        state.scroll_by(::Sebas::Admin::TUI::App::WHEEL_LINES)
        state.scroll.should eq(::Sebas::Admin::TUI::App::WHEEL_LINES)
      end
    end
  end
end
