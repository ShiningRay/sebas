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
              event = @termisu.poll_event(POLL_INTERVAL)
              case event
              when Termisu::Event::Key
                return KeyMap.from_termisu(event)
              when Termisu::Event::Resize
                next if @ignored_resize
                # R3：termisu 在部分终端唤醒早期会给 {0,0}，必须挡在渲染之前
                next if event.width <= 0 || event.height <= 0
                return ResizeEvent.new(event.width, event.height)
              when Termisu::Event::Tick, Termisu::Event::ModeChange
                next
              when Termisu::Event::Mouse
                next
              when nil
                # 超时无事件：交给上层 tick 处理，返回 nil 会被当成 EOF，
                # 故这里继续轮询（上层用独立 ticker 推进界面）。
                next
              else
                next
              end
            end
          rescue ::Exception
            nil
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
