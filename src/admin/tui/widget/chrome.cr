require "./box"
require "./layout"
require "./tab_bar"
require "./session_list"
require "./transcript"
require "./input_box"
require "./status_bar"
require "../console_state"

# 承载性验证用的界面外壳（M7.8-WP5 #584）。
#
# 本文件只给出 M7.3 三 Tab、M7.5 指标栏与 #511 进程分区在 widget 层上的
# **结构位**，不含任何业务语义：
#
# - Tab 只接收现成的标签字符串与激活下标，不知道 Agent / Today / Commitments 的
#   数据从哪来、怎么刷新（属 #430–#433）。
# - 指标栏只接收拼好的区段字符串，不解释 ctx / ttft / tok/s 的口径（属 #454）；
#   默认占位用 `PLACEHOLDER_SEGMENTS`，全部是 `n/a`。
# - 进程分区只接收现成的行记录，不接登记表、不发终止命令（属 #511）。
#
# 之所以独立成文件而不修改 `Composer`：本卡的结论就是「底座不用重写」，
# 三处外壳在 widget 层拼装即可；`Composer` 仍是现状对话视图的合成入口。
module Sebas
  module Admin
    module TUI
      module Widget
        module Chrome
          extend self

          # Tab 条的最小可读宽度：`[Agent][Today][Commitments]` 的显示宽度
          # 7 + 7 + 13 = 27，加两个分隔符与首列内边距，取 29。
          TAB_STRIP_MIN = 29
          # 指标栏占位四段的最短形态 `ctx n/a | ttft n/a` 量不出来时就靠截断，
          # 这里只作为「指标栏存在且非空」的下限。
          METRICS_MIN = 16

          # 指标栏占位：语义由 M7.5 #454 定义，本卡只留结构
          PLACEHOLDER_SEGMENTS = ["ctx n/a", "ttft n/a", "tok/s n/a", "cache n/a"]

          # 进程分区的行记录（只读快照，不是登记表本身）
          record ProcessRow,
            source : String,
            name : String,
            owner : String,
            elapsed : String

          # 三 Tab + 指标栏 + 进程分区同屏承载所需的最小总宽：
          # 左栏最窄 SIDEBAR_MIN(18) + 分栏线 1 + Tab 条最窄 TAB_STRIP_MIN(29)。
          # 指标栏横跨整宽（提案 §9.1：位于对话区与输入区之间），故不参与此式。
          def min_composite_width : Int32
            Layout::SIDEBAR_MIN + 1 + TAB_STRIP_MIN
          end

          # Tab 条一行；labels 为空时不占行高
          def tab_strip(labels : Array(String), active : Int32, width : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if labels.empty?
            items = labels.map_with_index do |label, index|
              TabBar::Item.new(label: label, active: index == active)
            end
            TabBar.render(items, width)
          end

          # 指标栏一行（固定区段，缺数据由调用方给 n/a）
          def metrics_bar(segments : Array(String), width : Int32) : Backdrop::Line
            text = segments.empty? ? PLACEHOLDER_SEGMENTS.join(" | ") : segments.join(" | ")
            Backdrop::Line.tone(Text.fit(" #{text}", width).text, Backdrop::Tone::Muted)
          end

          # 进程分区：折叠时只有一行计数，展开时先计数再列行。
          # 返回的行数不会超过 `max_rows`。
          def process_section(rows : Array(ProcessRow), open : Bool, width : Int32, max_rows : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if max_rows <= 0 || width <= 0
            marker = open ? Glyph::EXPANDED : Glyph::COLLAPSED
            header = "#{marker} Processes (#{rows.size})"
            lines = [Backdrop::Line.tone(Text.fit(header, width).text, Backdrop::Tone::Border)]
            return lines unless open
            rows.each do |row|
              break if lines.size >= max_rows
              text = "  #{row.source} #{row.name} #{row.owner} #{row.elapsed}"
              lines << Backdrop::Line.tone(Text.fit(text, width).text, Backdrop::Tone::Muted)
            end
            lines
          end

          # 承载性骨架：把三 Tab、指标栏、进程分区与现有 widget 铺到同一帧。
          # 只做结构拼装，不接任何数据源；返回行数恒等于 height。
          def compose(state : Sebas::Admin::TUI::ConsoleState, width : Int32, height : Int32,
                      tabs : Array(String), active_tab : Int32,
                      processes : Array(ProcessRow), processes_open : Bool) : Array(Backdrop::Line)
            total_width, total_height = Layout.viewport(width, height)
            studio = min_composite_width
            if total_width < studio
              return hint_frame(total_width, total_height, studio, total_width)
            end

            grid = Grid.new(total_width, total_height)
            sidebar = Layout.sidebar_width(total_width, state.list_hidden?)
            main = Layout.main_width(total_width, sidebar)
            input_top = total_height - Layout::INPUT_HEIGHT - 1
            metrics_row = input_top - 1
            body_top = 2
            body_rows = metrics_row - body_top

            grid.put(0, 0, Text.truncate(" Sebas TUI · Agent 主轴（骨架）", total_width), Backdrop::Tone::Border)
            grid.put(0, 1, Text.truncate(sidebar > 0 ? " Agents (Tab 切换)" : " Sebas", sidebar), Backdrop::Tone::Border)
            tab_strip(tabs, active_tab, main).each do |line|
              apply(grid, line, sidebar > 0 ? sidebar + 1 : 0, 1)
            end

            draw_sidebar(grid, state, processes, processes_open, sidebar, main, body_top, body_rows)
            draw_main(grid, state, sidebar, main, body_top, body_rows)
            apply(grid, metrics_bar(Array(String).new, main), sidebar > 0 ? sidebar + 1 : 0, metrics_row)
            InputBox.render(state, total_width).each_with_index do |line, index|
              apply(grid, line, 0, input_top + index)
            end
            apply(grid, StatusBar.render(state, total_width), 0, total_height - 1)
            grid.rich_lines
          end

          private def draw_sidebar(grid : Grid, state : Sebas::Admin::TUI::ConsoleState,
                                   processes : Array(ProcessRow), open : Bool,
                                   sidebar : Int32, main : Int32, top : Int32, rows : Int32) : Nil
            return if sidebar <= 0 || rows <= 0
            reserved = (rows // 3).clamp(1, 3)
            reserved = rows if reserved > rows
            sessions_rows = rows > reserved ? rows - reserved : 0
            SessionList.render(state, sidebar, sessions_rows).each_with_index do |line, index|
              break if index >= sessions_rows
              apply(grid, line, 0, top + index)
            end
            process_section(processes, open, sidebar, reserved).each_with_index do |line, index|
              row = top + sessions_rows + index
              break if row >= top + rows
              apply(grid, line, 0, row)
            end
            (top...(top + rows)).each { |row| grid.put(sidebar, row, Glyph::GUTTER, Backdrop::Tone::Border) }
          end

          private def draw_main(grid : Grid, state : Sebas::Admin::TUI::ConsoleState,
                                sidebar : Int32, main : Int32, top : Int32, rows : Int32) : Nil
            return if main <= 0 || rows <= 0
            column = sidebar > 0 ? sidebar + 1 : 0
            Transcript.render(state, main, rows).each_with_index do |line, index|
              break if index >= rows
              apply(grid, line, column, top + index)
            end
          end

          private def apply(grid : Grid, line : Backdrop::Line, column : Int32, row : Int32) : Nil
            return if row.negative? || row >= grid.height
            grid.put(column, row, line.text)
            line.spans.each do |span|
              ((column + span.start)...(column + span.stop)).each do |target|
                grid.set_tone(target, row, span.tone)
                grid.set_emphasis(target, row, span.emphasis)
              end
            end
          end

          private def hint_frame(width : Int32, height : Int32, needed : Int32, actual : Int32) : Array(Backdrop::Line)
            rows = Array(Backdrop::Line).new(height) { Backdrop::Line.plain(" " * width) }
            message = " 三 Tab + 指标栏 + 进程分区需 ≥#{needed} 列（当前 #{actual}）"
            rows[0] = Backdrop::Line.tone(Text.fit(message, width).text, Backdrop::Tone::Error)
            rows
          end
        end
      end
    end
  end
end
