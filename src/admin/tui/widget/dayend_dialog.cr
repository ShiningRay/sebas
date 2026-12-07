require "./box"
require "./layout"
require "./text"
require "../dayend_form"

# 日终四操作模态（M7.3-WP4 #432，契约 §3.5）。
#
# 与审批卡片同一套口径：先画自己的框，再整块落到字符网格上；矩形推算与
# 鼠标命中共用 `rect`，避免渲染与点击的行号漂移。模态期间别的按键一律
# 由 app 层拦下——这里只负责画。
module Sebas
  module Admin
    module TUI
      module Widget
        module DayEndDialog
          extend self

          MAX_WIDTH = 78
          MIN_WIDTH = 34
          PADDING   =  1

          # 卡片矩形（left, top, width, height）：正文区内居中，绝不盖住输入框。
          def rect(state : ConsoleState, grid_width : Int32, grid_height : Int32,
                   sidebar : Int32, main : Int32) : {Int32, Int32, Int32, Int32}
            form = state.dayend
            return {0, 0, 0, 0} if form.nil?
            body_height = Layout.body_height(grid_height)
            area = sidebar > 0 ? main : grid_width
            left_base = sidebar > 0 ? sidebar + 1 : 0
            width = area < MIN_WIDTH ? area : area.clamp(MIN_WIDTH, MAX_WIDTH)
            height = body_lines(state).size + 2
            height = {height, body_height}.min
            column = left_base + ((area - width) // 2).clamp(0, {area - width, 0}.max)
            top = Layout::HEADER_HEIGHT + ((body_height - height) // 2).clamp(0, {body_height - height, 0}.max)
            {column, top, width, height}
          end

          def draw(grid : Grid, state : ConsoleState, left : Int32, top : Int32,
                   box_width : Int32, box_height : Int32) : Nil
            return if box_width < 4 || box_height < 2
            grid.border(left, top, box_width, box_height)
            inner = [box_width - 2 - (PADDING * 2), 1].max
            lines = body_lines(state)
            lines.first(box_height - 2).each_with_index do |text, offset|
              row = top + 1 + offset
              break if row >= grid.height
              grid.blank(left + 1, row, [box_width - 2, 0].max)
              grid.put(left + 1 + PADDING, row, Text.truncate(text, inner), tone_for(offset, lines.size))
            end
          end

          # 表单正文（行数决定高度）。错误行只在有错时出现——不留空占位。
          def body_lines(state : ConsoleState) : Array(String)
            form = state.dayend
            return [] of String if form.nil?
            lines = [
              "日终四操作",
              "对象：▸ #{form.target.outcome}（#{form.target.id}）",
              op_line(form),
              "新计划时间（R 必填，RFC3339）：> #{field(form, DayEndField::PlannedAt)}",
              "原因（可选）：> #{field(form, DayEndField::Reason)}",
            ]
            lines << "错误：#{form.error}" if form.error
            lines << "[Enter] 确认 · [Esc] 取消 · ↑↓ 换行 · Tab 换字段"
            lines
          end

          # 四操作行：选中项用 ▸，改期被禁用时在原位标注（不藏起来）。
          def op_line(form : DayEndForm) : String
            parts = DayEndOp.values.map do |op|
              label = "[#{op.key}]#{op.label}"
              label += "（禁用）" if op.reschedule? && form.reschedule_disabled?
              op == form.op ? "▸#{label}" : label
            end
            "操作：#{parts.join(" ")}"
          end

          # 聚焦字段的草稿值；未聚焦的文本字段也给值（用户要能看到改了什么）
          private def field(form : DayEndForm, target : DayEndField) : String
            value = case target
                    in .planned_at? then form.planned_at
                    in .reason?     then form.reason
                    in .op?         then ""
                    end
            text = value.empty? ? "_" : value
            form.focus == target ? "#{text}▏" : text
          end

          def tone_for(row : Int32, total : Int32) : Backdrop::Tone
            return Backdrop::Tone::Border if row.zero?
            return Backdrop::Tone::Muted if row == total - 1
            Backdrop::Tone::Default
          end
        end
      end
    end
  end
end
