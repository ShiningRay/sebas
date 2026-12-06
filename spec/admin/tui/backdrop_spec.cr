require "spec"
require "../../../src/admin/tui/backdrop/screen_factory"
require "../../../src/admin/tui/render"
require "../../../src/admin/tui/console_state"

# M7.8-WP1 #580：termisu 底座验收。
# - 宽度逐字素簇迁移（CJK / emoji / 组合附加符 / 区域旗帜 / 制表符）
# - 无头后端的差量渲染：同状态重复绘制 0 字节
# - R1（无 TERM / TERM=dumb）不抛 Termisu::Error，降级为无头后端
# - R3（{0,0}）不产生 0 尺寸渲染
# - 按键归一化与字节解码
module Sebas
  describe "TUI termisu 底座（M7.8-WP1 #580）" do
    it "宽度按字素簇计算：CJK/emoji/组合符/区域旗帜/制表符" do
      width = ->(text : String) { ::Sebas::Admin::TUI::Render.display_width(text) }
      width.call("中文ab").should eq(6)
      width.call("👍").should eq(2)
      width.call("e\u0301").should eq(1)
      width.call("🇨🇳").should eq(2)
      width.call("│─▸↑…").should eq(5)
      width.call("").should eq(0)
    end

    it "同状态重复绘制不产生任何字节（差量渲染）" do
      output = IO::Memory.new
      screen = ::Sebas::Admin::TUI::Backdrop::HeadlessScreen.new(
        IO::Memory.new, output, width: 40, height: 6)
      rows = ["header", "中文行", "│─▸↑…", "", "", "status"].map { |row| ::Sebas::Admin::TUI::Backdrop::Line.plain(row) }
      screen.draw(rows, {5, 1})
      first = output.size
      first.should be > 0
      screen.draw(rows, {5, 1})
      output.size.should eq(first)
    end

    it "R1：无 TERM 时工厂降级为无头后端，不抛 Termisu::Error" do
      previous = ENV["TERM"]?
      begin
        ENV.delete("TERM")
        reader = IO::Memory.new
        writer = IO::Memory.new
        # IO::Memory 不是 TTY，必然走无头；这里断言的正是 R1 的判定入口
        screen = ::Sebas::Admin::TUI::Backdrop.open_screen(reader, writer, width: 30, height: 5)
        screen.terminal?.should be_false
        screen.close
      ensure
        if previous.nil?
          ENV.delete("TERM")
        else
          ENV["TERM"] = previous
        end
      end
    end

    it "R1：TERM=dumb 同样不走真实终端" do
      previous = ENV["TERM"]?
      begin
        ENV["TERM"] = "dumb"
        ::Sebas::Admin::TUI::Backdrop.terminal_available?(IO::Memory.new, IO::Memory.new).should be_false
      ensure
        if previous.nil?
          ENV.delete("TERM")
        else
          ENV["TERM"] = previous
        end
      end
    end

    it "R3：{0,0} 尺寸被钳到下限，不产生 0 宽渲染" do
      output = IO::Memory.new
      screen = ::Sebas::Admin::TUI::Backdrop::HeadlessScreen.new(
        IO::Memory.new, output, width: 0, height: 0)
      columns, rows = screen.size
      columns.should eq(::Sebas::Admin::TUI::Backdrop::HeadlessScreen::MIN_WIDTH)
      rows.should eq(::Sebas::Admin::TUI::Backdrop::HeadlessScreen::MIN_HEIGHT)
      screen.resize(0, 0)
      screen.size.should eq({columns, rows})
      screen.draw([::Sebas::Admin::TUI::Backdrop::Line.plain("x")], {1, 1})
      output.size.should be > 0
    end

    it "按键归一化：termisu 事件 → 语义键" do
      up = ::Sebas::Admin::TUI::Backdrop.key_event(::Sebas::Admin::TUI::Backdrop::Key::Up)
      up.key.should eq(::Sebas::Admin::TUI::Backdrop::Key::Up)
      converted = ::Sebas::Admin::TUI::Backdrop::KeyMap.from_termisu(
        Termisu::Event::Key.new(Termisu::Input::Key::LowerQ, Termisu::Input::Modifier::Ctrl))
      converted.key.should eq(::Sebas::Admin::TUI::Backdrop::Key::Unknown)
      ctrl_e = ::Sebas::Admin::TUI::Backdrop::KeyMap.from_termisu(
        Termisu::Event::Key.new(Termisu::Input::Key::LowerE, Termisu::Input::Modifier::Ctrl))
      ctrl_e.key.should eq(::Sebas::Admin::TUI::Backdrop::Key::CtrlE)
      plain = ::Sebas::Admin::TUI::Backdrop::KeyMap.from_termisu(
        Termisu::Event::Key.new(Termisu::Input::Key::UpperF))
      plain.key.should eq(::Sebas::Admin::TUI::Backdrop::Key::Char)
      plain.char.should eq('F')
    end

    it "字节解码：ANSI 序列、控制键、跨边界半个序列" do
      decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
      decoder.feed("\e[A").map { |event| event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([::Sebas::Admin::TUI::Backdrop::Key::Up])
      decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
      decoder.feed("你好\r\t").map { |event| event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([
        ::Sebas::Admin::TUI::Backdrop::Key::Char,
        ::Sebas::Admin::TUI::Backdrop::Key::Char,
        ::Sebas::Admin::TUI::Backdrop::Key::Enter,
        ::Sebas::Admin::TUI::Backdrop::Key::Tab,
      ])
      decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
      decoder.feed("\e[").should be_empty
      decoder.feed("A").map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([::Sebas::Admin::TUI::Backdrop::Key::Up])
    end

    it "无头后端一次 read 里的多个键不会被吞掉" do
      reader, writer = IO.pipe
      screen = ::Sebas::Admin::TUI::Backdrop::HeadlessScreen.new(
        reader, IO::Memory.new, width: 20, height: 4)
      writer.print "ab\r"
      writer.flush
      events = [] of ::Sebas::Admin::TUI::Backdrop::ScreenEvent
      3.times { events << (screen.read_event || raise "缺少按键事件") }
      events.map { |event| event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key }
        .should eq([::Sebas::Admin::TUI::Backdrop::Key::Char,
                    ::Sebas::Admin::TUI::Backdrop::Key::Char,
                    ::Sebas::Admin::TUI::Backdrop::Key::Enter])
    end
  end
end
