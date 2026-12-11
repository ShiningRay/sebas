require "./box"
require "./layout"
require "./agent_detail"
require "./agent_list"
require "./content_rect"
require "./session_list"
require "./tab_bar"
require "./transcript"
require "./input_box"
require "./status_bar"
require "./metrics_bar"
require "./approval_card"
require "./today_view"
require "./commitments_view"
require "./agent_wizard_dialog"
require "./dayend_dialog"
require "./process_panel"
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
            draw_tab_bar(grid, state, total_width)
            draw_body(grid, state, sidebar, main, body_height, Layout::HEADER_HEIGHT, total_width)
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

          # 三 Tab 骨架（M7.3-WP2 #430）：Ctrl-T 循环，占第 1 行。
          # 帧首两行固定（标题 + Tab 栏），窄到放不下时这一行留空，
          # 不做「正文上移」——行号是鼠标命中与光标定位的共同口径。
          private def draw_tab_bar(grid : Grid, state : ConsoleState, width : Int32) : Nil
            return if width < TAB_STRIP_WIDTH
            items = ConsoleTab.values.map do |tab|
              TabBar::Item.new(tab.title, nil, tab == state.tab)
            end
            line = TabBar.render(items, width).first?
            grid.put(0, 1, line.text, Backdrop::Tone::Muted) if line
          end

          # 放 Tab 栏的最小宽度（三段标签 + 分隔符）
          TAB_STRIP_WIDTH = 40

          private def draw_body(grid : Grid, state : ConsoleState,
                                sidebar : Int32, main : Int32, body_height : Int32,
                                top : Int32, total_width : Int32) : Nil
            if sidebar > 0
              left_rows = left_panel(state, sidebar, body_height, total_width)
              left_rows.each_with_index do |line, index|
                break if index >= body_height
                apply_spans(grid, line, 0, top + index)
              end
              (top...(top + body_height)).each do |index|
                grid.put(sidebar, index, Glyph::GUTTER, Backdrop::Tone::Border)
              end
            end
            right_rows = right_panel(state, main, body_height, total_width)
            right_rows.each_with_index do |line, index|
              break if index >= body_height
              apply_spans(grid, line, sidebar > 0 ? sidebar + 1 : 0, top + index)
            end
          end

          # 左栏：Agent Tab 列 Agent（#430），其余 Tab 列会话（Today/Commitments
          # 的专属左栏归后续卡）。选中态沿用同一份 ConsoleState。
          #
          # `agents.list` 还没回来（或网关拒绝该命令）时退回会话列表：
          # 此时没有可信的 Agent 主数据，画一张空左栏只会让人以为配置没了。
          private def left_panel(state : ConsoleState, sidebar : Int32,
                                 body_height : Int32, total_width : Int32) : Array(Backdrop::Line)
            base = if state.tab.agent? && !state.agents.empty?
                     AgentList.render(state, sidebar, body_height)
                   else
                     SessionList.render(state, sidebar, body_height)
                   end
            # 进程分区（M8.5-WP5 #591）：左栏顶层、与 Agents 同级。折叠时恰好
            # 一行计数；展开时按窄终端上限列行，超出正文高的部分不进本帧。
            section = ProcessPanel.section(state, sidebar, total_width, body_height)
            return base if section.empty?
            keep = body_height - section.size
            rows = keep.positive? ? base.first(keep) : Array(Backdrop::Line).new
            rows + section.first(body_height - rows.size)
          end

          # 主区：Agent Tab 上半是元数据 + 该 Agent 的 Session 列表（#431），
          # 下半仍是对话流；其余 Tab 显示占位页。
          private def right_panel(state : ConsoleState, main : Int32,
                                  body_height : Int32, total_width : Int32) : Array(Backdrop::Line)
            # 进程详情优先于 Tab 内容：选中进程后主区就是它的明细（Esc 退出焦点
            # 即回到原 Tab 页面，Tab 与三 Tab 信息架构不变）。
            if state.process_focus? && state.selected_process && Widget::ProcessPanel.row_limit(total_width) > 0
              return ProcessPanel.detail(state, main, body_height)
            end
            return TodayView.render(state, main, body_height) if state.tab.today?
            return CommitmentsView.render(state, main, body_height) if state.tab.commitments?
            return tab_placeholder_panel(state, main, body_height) unless state.tab.agent?
            return Transcript.render(state, main, body_height) if state.agents.empty?
            grid = Grid.new(main, body_height)
            # 指标栏占正文区底部：折叠 1 行、展开 4 行，对话区相应收缩，
            # 始终不压输入框（M7.5-WP4 #454）。
            bar = MetricsBar.render(state.current_metrics, main)
            content_height = body_height - bar.size
            detail_height = AgentDetail.height_for(state, content_height)
            AgentDetail.render(state, main, detail_height).each_with_index do |line, index|
              break if index >= content_height
              apply_spans(grid, line, 0, index)
            end
            remaining = content_height - detail_height
            if remaining.positive?
              Transcript.render(state, main, remaining).each_with_index do |line, index|
                row = detail_height + index
                break if row >= content_height
                apply_spans(grid, line, 0, row)
              end
            end
            bar.each_with_index do |line, index|
              apply_spans(grid, line, 0, content_height + index)
            end
            grid.rich_lines
          end

          private def tab_placeholder_panel(state : ConsoleState, main : Int32,
                                            body_height : Int32) : Array(Backdrop::Line)
            grid = Grid.new(main, body_height)
            grid.put(0, 0, Text.truncate(tab_placeholder(state.tab), main), Backdrop::Tone::Muted)
            grid.rich_lines
          end

          private def tab_placeholder(tab : ConsoleTab) : String
            case tab
            in .agent?       then ""
            in .today?       then " Today 视图归 #432"
            in .commitments? then " Commitments 视图已落地（#433）"
            end
          end

          private def draw_input(grid : Grid, state : ConsoleState,
                                 width : Int32, body_height : Int32) : Nil
            rows = InputBox.render(state, width)
            rows.each_with_index do |line, index|
              row = Layout::HEADER_HEIGHT + body_height + index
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
          #
          # 绘制顺序：日终表单在下，审批卡在上（审批未决时不让开表单，二者不会
          # 同时存在；这里的顺序只是防御性的确定行为）。
          private def overlay_modal(grid : Grid, state : ConsoleState,
                                    sidebar : Int32, main : Int32) : Nil
            if state.wizard_open?
              column, top, box_width, box_height =
                AgentWizardDialog.rect(state, grid.width, grid.height, sidebar, main)
              AgentWizardDialog.draw(grid, state, column, top, box_width, box_height)
            end
            if state.dayend_open?
              column, top, box_width, box_height =
                DayEndDialog.rect(state, grid.width, grid.height, sidebar, main)
              DayEndDialog.draw(grid, state, column, top, box_width, box_height)
            end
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
