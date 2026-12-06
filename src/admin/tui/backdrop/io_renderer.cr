require "termisu"

# 无头渲染后端（M7.8-WP1 #580 Q5=A）：把一个 `Termisu::Renderer` 写到任意 IO。
#
# 用途有两个，共用同一份实现：
#
# - spec：`app_spec` 用 `IO::Memory` 注入 stdout，再把收到的字节喂给
#   `Termisu::Testing::Screen`，断言屏幕内容与宽度；
# - 生产降级：`sebas tui` 在非 TTY（systemd / cron / `ssh host sebas tui | cat`）
#   下没有真实终端可接管，仍要把界面渲染成可读文本，而不是抛异常退出。
#
# 关键约束：`Termisu::Terminal` 承担了「未变更即不重绘」的快路径；这里没有
# Terminal，因此本类自己记录光标与样式状态，**重复渲染同一状态必须产出 0 字节**
# （验收项：idle frame 0 bytes）。为此 `write` 只在内容非空时落字节，
# `move_cursor` 只在目标与当前记录不同时落字节。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 纯 IO 渲染器：实现 `Termisu::Renderer` 的 18 个抽象方法。
        class IORenderer < Termisu::Renderer
          getter io : IO
          getter? closed : Bool = false

          @foreground : Termisu::Color = Termisu::Color.default
          @background : Termisu::Color = Termisu::Color.default
          @attributes : Termisu::Attribute = Termisu::Attribute::None
          @cursor_x : Int32? = nil
          @cursor_y : Int32? = nil
          @cursor_visible : Bool = true
          @flush_count : Int32 = 0

          def initialize(@io : IO, @columns : Int32, @rows : Int32)
          end

          # 尺寸变化（resize）后由调用方更新；`Terminal` 之外的渲染器没有
          # 自己探测尺寸的能力（IO 可能是内存或管道）。
          def resize(columns : Int32, rows : Int32) : Nil
            @columns = columns
            @rows = rows
          end

          # flush 次数（spec 用来断言「同一状态重绘 0 字节」时对比前后 io.size）
          getter flush_count : Int32

          def size : {Int32, Int32}
            {@columns, @rows}
          end

          def write(data : String, columns_advanced = 0) : Nil
            return if data.empty?
            @io << data
            advance_cursor(columns_advanced) if columns_advanced > 0
          end

          def move_cursor(x : Int32, y : Int32) : Nil
            return if @cursor_x == x && @cursor_y == y
            @cursor_x = x
            @cursor_y = y
            @io << "\e[" << (y + 1) << ';' << (x + 1) << 'H'
          end

          def show_cursor : Nil
            return if @cursor_visible
            @cursor_visible = true
            @io << "\e[?25h"
          end

          def hide_cursor : Nil
            return unless @cursor_visible
            @cursor_visible = false
            @io << "\e[?25l"
          end

          def foreground=(color : Termisu::Color) : Nil
            return if color == @foreground
            @foreground = color
            emit_sgr
          end

          def background=(color : Termisu::Color) : Nil
            return if color == @background
            @background = color
            emit_sgr
          end

          def reset_attributes : Nil
            return if @attributes == Termisu::Attribute::None && @foreground == Termisu::Color.default && @background == Termisu::Color.default
            @attributes = Termisu::Attribute::None
            @foreground = Termisu::Color.default
            @background = Termisu::Color.default
            @io << "\e[0m"
          end

          def enable_bold : Nil
            toggle_attribute(Termisu::Attribute::Bold)
          end

          def enable_underline : Nil
            toggle_attribute(Termisu::Attribute::Underline)
          end

          def enable_reverse : Nil
            toggle_attribute(Termisu::Attribute::Reverse)
          end

          def enable_blink : Nil
            toggle_attribute(Termisu::Attribute::Blink)
          end

          def enable_dim : Nil
            toggle_attribute(Termisu::Attribute::Dim)
          end

          def enable_cursive : Nil
            toggle_attribute(Termisu::Attribute::Cursive)
          end

          def enable_hidden : Nil
            toggle_attribute(Termisu::Attribute::Hidden)
          end

          def enable_strikethrough : Nil
            toggle_attribute(Termisu::Attribute::Strikethrough)
          end

          def flush : Nil
            @io.flush
            @flush_count += 1
          end

          def close : Nil
            return if @closed
            @closed = true
            @io.flush
          end

          private def toggle_attribute(attribute : Termisu::Attribute) : Nil
            return if @attributes.includes?(attribute)
            @attributes = @attributes | attribute
            emit_sgr
          end

          private def emit_sgr : Nil
            @io << "\e[" << sgr_params << 'm'
          end

          private def sgr_params : String
            codes = [] of String
            codes << sgr_color(@foreground, 30) unless @foreground == Termisu::Color.default
            codes << sgr_color(@background, 40) unless @background == Termisu::Color.default
            codes << "1" if @attributes.bold?
            codes << "2" if @attributes.dim?
            codes << "3" if @attributes.cursive?
            codes << "4" if @attributes.underline?
            codes << "5" if @attributes.blink?
            codes << "7" if @attributes.reverse?
            codes << "8" if @attributes.hidden?
            codes << "9" if @attributes.strikethrough?
            codes.empty? ? "0" : codes.join(';')
          end

          private def sgr_color(color : Termisu::Color, base : Int32) : String
            case color.mode
            when .ansi8?
              (base + color.index).to_s
            when .ansi256?
              "#{base + 8};5;#{color.index}"
            else
              "#{base + 8};2;#{color.r};#{color.g};#{color.b}"
            end
          end

          private def advance_cursor(columns) : Nil
            if x = @cursor_x
              @cursor_x = x + columns
            end
          end
        end
      end
    end
  end
end
