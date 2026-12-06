require "termisu"
require "./key"
require "./screen"
require "./io_renderer"

# 真实终端后端（M7.8-WP1 #580）：termisu 接管 raw / alt-screen / 输入解析 /
# resize / bracketed paste / mouse。
#
# 与无头后端的分界：本类只在 `Screen.interactive?` 为真的路径上构造，
# 并且构造失败（非常规 TERM、接管失败）由 `Screen.open` 捕获后降级到
# `HeadlessScreen`，不会把 `Termisu::Error` 冒到 `sebas tui` 的调用方。
module Sebas
  module Admin
    module TUI
      module Backdrop
        class TerminalScreen < Screen
          # termisu 的事件轮询周期（16ms ≈ 60fps）：界面本身由 tick 驱动重绘，
          # 这里只保证按键/缩放能及时醒来。
          POLL_INTERVAL = 16.milliseconds

          @termisu : Termisu
          @ignored_resize = false
          @pasting = false
          @paste_buffer = ::String::Builder.new
          @fixed_width : Int32? = nil
          @fixed_height : Int32? = nil

          def initialize(width : Int32? = nil, height : Int32? = nil)
            @termisu = Termisu.new
            # 卡片要求：括号粘贴与鼠标模式默认开启（真实终端里 Ctrl+V 粘贴
            # 与滚轮/点击才有语义）
            @termisu.enable_bracketed_paste
            @termisu.enable_mouse
            # 显式注入尺寸（`--width/--height`）时固定视口，不跟随后续 resize
            @fixed_width = width
            @fixed_height = height
            @ignored_resize = !width.nil? && !height.nil?
          end

          def terminal? : Bool
            true
          end

          def size : {Int32, Int32}
            columns, rows = @termisu.size
            {@fixed_width || columns, @fixed_height || rows}
          end

          def draw(rows : Array(Backdrop::Line), cursor : Tuple(Int32, Int32)?) : Nil
            columns, height = size
            @termisu.clear
            rows.each_with_index do |row, index|
              break if index >= height
              Canvas.each_grapheme(row.text) do |column, grapheme|
                break if column >= columns
                @termisu.set_cell(column, index, grapheme.to_s,
                  fg: cell_color(row, column), attr: cell_attribute(row, column))
              end
            end
            @termisu.render
            if cursor
              @termisu.set_cursor((cursor[1] - 1).clamp(0, columns - 1),
                (cursor[0] - 1).clamp(0, height - 1))
              @termisu.show_cursor
            else
              @termisu.hide_cursor
            end
          end

          @colors = Theme.colors?(true, ENV["TERM"]?)

          def colorize(colors : Bool) : Nil
            @colors = colors
          end

          private def cell_color(row : Backdrop::Line, column : Int32) : Termisu::Color
            return Termisu::Color.default unless @colors
            Palette.color(row.tone_at(column), true) || Termisu::Color.default
          end

          # 字形同样受配色开关管：关色时不发任何 SGR（含 \e[1m）
          private def cell_attribute(row : Backdrop::Line, column : Int32) : Termisu::Attribute
            return Termisu::Attribute::None unless @colors
            case row.emphasis_at(column)
            in Emphasis::Bold   then Termisu::Attribute::Bold
            in Emphasis::Italic then Termisu::Attribute::Cursive
            in Emphasis::None   then Termisu::Attribute::None
            end
          end

          def read_event : ScreenEvent?
            loop do
              resolved = resolve(@termisu.poll_event(POLL_INTERVAL))
              return resolved if resolved
            end
          rescue ::Exception
            nil
          end

          # 单个 termisu 事件 → 界面事件；返回 nil 表示「这条事件不产生界面动作」，继续轮询。
          private def resolve(event : ::Termisu::Event::Any?) : ScreenEvent?
            case event
            when ::Termisu::Event::Key    then screen_key(event)
            when ::Termisu::Event::Resize then resize_event(event)
            when ::Termisu::Event::Mouse  then mouse_event(event)
            end
          end

          private def screen_key(event : ::Termisu::Event::Key) : ScreenEvent?
            return collect_paste(event) if @pasting
            return back_to_pasting(event) if event.key.paste_start?
            KeyMap.from_termisu(event)
          end

          # R3：termisu 在部分终端唤醒早期会给 {0,0}，必须挡在渲染之前。
          private def resize_event(event : ::Termisu::Event::Resize) : ScreenEvent?
            return if @ignored_resize
            return if event.width <= 0 || event.height <= 0
            ResizeEvent.new(event.width, event.height)
          end

          # 粘贴态：PasteEnd 收尾，其它键（含 Enter）都算正文，绝不逐行发送。
          private def collect_paste(event : ::Termisu::Event::Key) : ScreenEvent?
            unless event.key.paste_end?
              append_paste(event)
              return
            end
            text = @paste_buffer.to_s
            @paste_buffer = ::String::Builder.new
            @pasting = false
            PasteEvent.new(text)
          end

          # PasteStart 本身不进正文，返回 nil 表示「继续等」。
          private def back_to_pasting(event : Termisu::Event::Key) : ScreenEvent?
            @pasting = true
            @paste_buffer = ::String::Builder.new
            nil
          end

          private def append_paste(event : Termisu::Event::Key) : Nil
            return if event.key.enter?
            char = event.char
            @paste_buffer << char if char
          end

          # termisu 鼠标坐标是 1 基，统一减 1 成 0 基（与 Grid 坐标一致）。
          private def mouse_event(event : Termisu::Event::Mouse) : MouseEvent
            button = case event.button
                     when .left?       then MouseButton::Left
                     when .middle?     then MouseButton::Middle
                     when .right?      then MouseButton::Right
                     when .wheel_up?   then MouseButton::WheelUp
                     when .wheel_down? then MouseButton::WheelDown
                     else                   MouseButton::None
                     end
            MouseEvent.new(button, event.x - 1, event.y - 1, event.motion?)
          end

          def close : Nil
            @termisu.close
          rescue ::Exception
            nil
          end
        end
      end
    end
  end
end
