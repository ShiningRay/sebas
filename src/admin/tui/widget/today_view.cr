require "./box"
require "./text"
require "../today_data"

# Today Tab 主区（M7.3-WP4 #432，契约 §3.5）：六段固定顺序只读视图。
#
# 六段顺序由契约钉死：当前事项 → 下一固定承诺 → 今日任务 → Projection →
# 容量缺口 → Inbox。本项目**不改顺序、不重排**：Capacity/风险段直接画
# `today.view.risks` 的原文，容量缺口由后端算，界面不另算一遍。
module Sebas
  module Admin
    module TUI
      module Widget
        # 一段（标题 + 行）。渲染与鼠标命中读同一份行表，避免行号漂移。
        record TodayRow, row : Int32, item : TodayItem?

        module TodayView
          extend self

          # 今日任务段的容量口径：沿用 `today.view` 的缺省（后端 capacity 缺省 1，
          # 界面不自造一个更大的数——那会让「容量缺口」按客户端的私货算）。
          DEFAULT_CAPACITY = 1

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            build(state, width, height).first
          end

          # 渲染行 + 条目行号映射（鼠标命中用）
          def build(state : ConsoleState, width : Int32, height : Int32) : {Array(Backdrop::Line), Array(TodayRow)}
            return {Array(Backdrop::Line).new, Array(TodayRow).new} if width <= 0 || height <= 0
            grid = Grid.new(width, height)
            rows = Array(TodayRow).new
            row = draw_header(grid, state, width, height)
            row = draw_sections(grid, state, width, height, row, rows)
            draw_footer(grid, state, width, height) if row < height
            {grid.rich_lines, rows}
          end

          private def draw_header(grid : Grid, state : ConsoleState, width : Int32, height : Int32) : Int32
            now = Time.utc
            title = " Today · #{now.to_s("%Y-%m-%d")}（#{weekday(now)}）"
            meta = "最后更新于 #{state.today.age_text(now)} · Ctrl-R 刷新"
            put(grid, 0, Text.truncate(title, width), Backdrop::Tone::Border, width, height)
            put(grid, 1, Text.truncate(" #{meta}", width), Backdrop::Tone::Muted, width, height)
          end

          private def weekday(now : Time) : String
            {"周日", "周一", "周二", "周三", "周四", "周五", "周六"}[now.day_of_week.value - 1]
          end

          private def draw_sections(grid : Grid, state : ConsoleState, width : Int32, height : Int32,
                                    start : Int32, rows : Array(TodayRow)) : Int32
            data = state.today
            row = start
            row = section(grid, "当前事项", width, height, row, rows, state,
              data.current, data.current.empty? ? TodayData::NO_CURRENT : nil)
            row = section(grid, "下一固定承诺", width, height, row, rows, state,
              data.next_fixed.try { |fixed| [fixed] } || [] of TodayItem, "无下一固定承诺")
            row = section(grid, "今日任务（#{data.tasks.size} 项，容量 #{DEFAULT_CAPACITY}）",
              width, height, row, rows, state, data.tasks, "无今日任务")
            row = projection_section(grid, "Projection（临时，未 Pin）", width, height, row,
              data.projections, "无 Projection")
            row = risk_section(grid, width, height, row, data.risks)
            section(grid, "Inbox（#{data.inbox.size} 项）", width, height, row, rows, state,
              data.inbox, nil)
          end

          # 一条承诺段（当前事项/下一固定承诺/今日任务/Inbox 共用）
          private def section(grid : Grid, title : String, width : Int32, height : Int32, start : Int32,
                              rows : Array(TodayRow), state : ConsoleState, items : Array(TodayItem),
                              empty_text : String?) : Int32
            # 空段且没有空态文案 → 整段隐藏（契约 §3.5：Inbox 空段整段隐藏）
            return start if items.empty? && empty_text.nil?
            row = put(grid, start, " ▶ #{title}", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            if items.empty?
              return put(grid, row, "   #{empty_text}", Backdrop::Tone::Muted, width, height)
            end
            items.each do |item|
              break if row >= height
              selected = state.selected_today_id == item.id
              rows << TodayRow.new(row, item)
              row = put(grid, row, item_line(item, selected, width), tone_for(item, selected), width, height)
            end
            row
          end

          private def projection_section(grid : Grid, title : String, width : Int32, height : Int32,
                                         start : Int32, items : Array(TodayProjection),
                                         empty_text : String) : Int32
            row = put(grid, start, " ▶ #{title}", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            return put(grid, row, "   #{empty_text}", Backdrop::Tone::Muted, width, height) if items.empty?
            items.each do |projection|
              break if row >= height
              actual = projection.actual ? " 实际 #{projection.actual}" : ""
              text = "   • #{projection.commitment_id}  #{projection.planned_window}#{actual}"
              row = put(grid, row, text, Backdrop::Tone::Default, width, height)
            end
            row
          end

          # 容量与风险：risks 是后端原文（含 #77 冻结口径的提醒通道标注），
          # 单行过长按宽度折行，避免把「容量缺口」截半。
          private def risk_section(grid : Grid, width : Int32, height : Int32, start : Int32,
                                   risks : Array(String)) : Int32
            row = put(grid, start, " ▶ 容量与风险", Backdrop::Tone::Muted, width, height)
            return row if row >= height
            if risks.empty?
              return put(grid, row, "   无容量缺口", Backdrop::Tone::Muted, width, height)
            end
            risks.each_with_index do |risk, index|
              break if row >= height
              tone = index.zero? ? Backdrop::Tone::Muted : Backdrop::Tone::Error
              Text.wrap("   #{risk}", width).each do |line|
                break if row >= height
                row = put(grid, row, line, tone, width, height)
              end
            end
            row
          end

          private def item_line(item : TodayItem, selected : Bool, width : Int32) : String
            marker = selected ? Glyph::SELECTED : "•"
            due = TodayData.due_label(item.due_at)
            prepare = item.prepare_window ? "  预计 #{item.prepare_window}" : ""
            Text.truncate("   #{marker} #{item.outcome}  due #{due}#{prepare}", width)
          end

          # overdue 用警示色：这类条目在日终只能完成/缩范围/退 Inbox
          private def tone_for(item : TodayItem, selected : Bool) : Backdrop::Tone
            return Backdrop::Tone::Error if item.state == "overdue"
            selected ? Backdrop::Tone::Selected : Backdrop::Tone::Default
          end

          private def draw_footer(grid : Grid, state : ConsoleState, width : Int32, height : Int32) : Nil
            return if state.today.selectable.empty?
            put(grid, height - 1, " [Ctrl-D] 日终四操作 · [Ctrl-R] 刷新", Backdrop::Tone::Muted, width, height)
          end

          private def put(grid : Grid, row : Int32, text : String, tone : Backdrop::Tone,
                          width : Int32, height : Int32) : Int32
            return row if row.negative? || row >= height
            grid.put(0, row, Text.truncate(text, width), tone)
            row + 1
          end
        end
      end
    end
  end
end
