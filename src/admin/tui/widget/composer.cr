require "./box"
require "./layout"
require "./session_list"
require "./transcript"
require "./input_box"
require "./status_bar"
require "./approval_card"
require "../console_state"

# 帧合成（M7.8-WP2 #581）：把各 widget 铺到同一张字符网格上。
#
# 布局（自上而下）：
#   [0]            标题行（会话键 + Tab 提示）
#   [1, body_end)  正文：左栏会话列表 │ 主区对话流
#   [...]          输入框 3 行
#   [last]         状态行
#
# 审批卡片在正文之上居中叠加。所有 widget 只往网格写，最终由网格给出定宽
# 文本行与语义色区间——这样边框、宽字素、叠加都不会错位。
module Sebas
  module Admin
    module TUI
      module Widget
        module Composer
          extend self

          def compose(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            total_width, total_height = Layout.viewport(width, height)
            # 窄到放不下分栏时只给一行可读提示，不做残缺布局
            if Layout.cramped?(total_width)
              return cramped_frame(total_width, total_height)
            end

            grid = Grid.new(total_width, total_height)
            sidebar = Layout.sidebar_width(total_width, state.list_hidden?)
            main = Layout.main_width(total_width, sidebar)
            body_height = Layout.body_height(total_height)

            draw_header(grid, state, sidebar, total_width)
            draw_body(grid, state, sidebar, main, body_height)
            draw_input(grid, state, total_width, body_height)
            draw_status(grid, state, total_width, total_height)
            overlay_modal(grid, state, sidebar, main)
            grid.rich_lines
          end

          # 过窄时不做残缺布局：整帧只给一行提示 + 空行，行数仍等于高度，
          # 以免调用方按固定行列写光标时错位。
          private def cramped_frame(width : Int32, height : Int32) : Array(Backdrop::Line)
            rows = Array(Backdrop::Line).new(height) { Backdrop::Line.plain(" " * width) }
            message = " 终端过窄（需 ≥#{Layout::MIN_USABLE_WIDTH} 列，当前 #{width}）· Tab 隐藏左栏"
            rows[0] = Backdrop::Line.tone(Text.fit(message, width).text, Backdrop::Tone::Error)
            rows
          end

          # 帧几何（鼠标命中用）：与 compose 走同一套 Layout 计算
          def geometry(width : Int32, height : Int32, list_hidden : Bool) : {Int32, Int32, Int32, Int32, Int32}
            total_width, total_height = Layout.viewport(width, height)
            sidebar = Layout.sidebar_width(total_width, list_hidden)
            main = Layout.main_width(total_width, sidebar)
            {total_width, total_height, sidebar, main, Layout.body_height(total_height)}
          end

          private def draw_header(grid : Grid, state : ConsoleState,
                                  sidebar : Int32, width : Int32) : Nil
            key = state.selected_key || "(no session)"
            list_flag = state.list_hidden? ? "Tab 显示列表" : "Tab 隐藏列表"
            grid.put(0, 0, Text.truncate(" Sebas TUI │ #{key} │ #{list_flag}", width),
              Backdrop::Tone::Border)
          end

          private def draw_body(grid : Grid, state : ConsoleState,
                                sidebar : Int32, main : Int32, body_height : Int32) : Nil
            if sidebar > 0
              left_rows = SessionList.render(state, sidebar, body_height)
              left_rows.each_with_index do |line, index|
                break if index >= body_height
                apply_spans(grid, line, 0, 1 + index)
              end
              (1..body_height).each do |index|
                grid.put(sidebar, index, Glyph::GUTTER, Backdrop::Tone::Border)
              end
            end
            right_rows = Transcript.render(state, main, body_height)
            right_rows.each_with_index do |line, index|
              break if index >= body_height
              apply_spans(grid, line, sidebar > 0 ? sidebar + 1 : 0, 1 + index)
            end
          end

          private def draw_input(grid : Grid, state : ConsoleState,
                                 width : Int32, body_height : Int32) : Nil
            rows = InputBox.render(state, width)
            rows.each_with_index do |line, index|
              row = 1 + body_height + index
              break if row >= grid.height - 1
              apply_spans(grid, line, 0, row)
            end
          end

          private def draw_status(grid : Grid, state : ConsoleState,
                                  width : Int32, height : Int32) : Nil
            line = StatusBar.render(state, width)
            apply_spans(grid, line, 0, height - 1)
          end

          # 把一行逻辑行连同语义色区间贴到网格
          private def apply_spans(grid : Grid, line : Backdrop::Line,
                                  column : Int32, row : Int32) : Nil
            return if row.negative? || row >= grid.height
            grid.put(column, row, line.text)
            line.spans.each do |span|
              start = column + span.start
              stop = column + span.stop
              (start...stop).each do |target|
                grid.set_tone(target, row, span.tone)
                grid.set_emphasis(target, row, span.emphasis)
              end
            end
          end

          # 模态卡片叠在正文区之上（左栏可见时只压主区）：在可用区里居中，
          # 且**必须**夹在正文区内——不能盖住输入框或越出右边界。
          private def overlay_modal(grid : Grid, state : ConsoleState,
                                    sidebar : Int32, main : Int32) : Nil
            card = state.pending_approval
            return if card.nil?
            column, top, box_width, box_height =
              ApprovalDialog.rect(state, card, grid.width, grid.height, sidebar, main)
            ApprovalDialog.draw(grid, state, card, column, top, box_width, box_height)
          end
        end
      end
    end
  end
end
