require "./box"
require "./text"
require "../console_state"

# 审批卡片 widget（M7.8-WP2 #581）。
#
# 旧实现是「把 `┌─┐` 串手工拼好，再用 `overlay_text` 按显示列切片贴到某行上」——
# 一遇到宽字素就得重新数字节，边框会压字。现在改成：先画卡片自身的框，
# 再整块落到字符网格上，边框与内容的列位置都由网格保证。
module Sebas
  module Admin
    module TUI
      module Widget
        module ApprovalDialog
          extend self

          MAX_WIDTH = 76
          MIN_WIDTH = 32
          # 卡片内容左右各留一列内边距
          PADDING = 1

          # 卡片尺寸：宽度由可用区决定（不小于 MIN_WIDTH，除非可用区更窄），
          # 高度 = 正文行数 + 上下边框。
          def box_size(state : ConsoleState, card : ::Sebas::Admin::TUI::ApprovalCard,
                       available : Int32) : {Int32, Int32}
            width = clamp_width(available)
            {width, body_lines(state, card).size + 2}
          end

          def clamp_width(available : Int32) : Int32
            return available if available < MIN_WIDTH
            available.clamp(MIN_WIDTH, MAX_WIDTH)
          end

          # 卡片在正文区内的矩形（left, top, width, height）。渲染与鼠标命中
          # 共用同一份推算，避免两处行号漂移。
          def rect(state : ConsoleState, card : ::Sebas::Admin::TUI::ApprovalCard,
                   grid_width : Int32, grid_height : Int32, sidebar : Int32, main : Int32) : {Int32, Int32, Int32, Int32}
            body_height = Layout.body_height(grid_height)
            area = sidebar > 0 ? main : grid_width
            left_base = sidebar > 0 ? sidebar + 1 : 0
            width, height = box_size(state, card, area)
            height = {height, body_height}.min
            width = {width, area}.min
            column = left_base + ((area - width) // 2).clamp(0, {area - width, 0}.max)
            top = Layout::HEADER_HEIGHT + ((body_height - height) // 2).clamp(0, {body_height - height, 0}.max)
            {column, top, width, height}
          end

          # 提示行各按钮的列区间（相对卡片左边界）。`deny_only` 卡片收起批准入口：
          # 摘要展示不完整时只允许拒绝（契约 §6.1）。
          BUTTONS           = [{"y 批准", :approve}, {"n 拒绝", :deny}, {"Esc 稍后", :later}]
          DENY_ONLY_BUTTONS = [{"n 拒绝", :deny}, {"Esc 稍后", :later}]

          # 当前卡片实际可点的按钮集
          def self.buttons_for(card : ::Sebas::Admin::TUI::ApprovalCard) : Array(Tuple(String, Symbol))
            card.approve_allowed ? BUTTONS : DENY_ONLY_BUTTONS
          end

          # 卡片内坐标 → 动作；不在卡片上或不在提示行返回 nil
          def hit(state : ConsoleState, card : ::Sebas::Admin::TUI::ApprovalCard,
                  rect : {Int32, Int32, Int32, Int32}, column : Int32, row : Int32) : Symbol?
            left, top, width, height = rect
            return if column < left || column >= left + width
            return if row < top || row >= top + height
            hint_row = top + height - 2
            return unless row == hint_row
            offset = column - (left + 1 + PADDING)
            return if offset.negative?
            segments = body_lines(state, card).last
            cursor = 0
            buttons_for(card).each do |(label, action)|
              index = segments.index(label, cursor)
              next if index.nil?
              start = index
              stop = index + label.size
              return action if offset >= start && offset < stop
              cursor = stop
            end
            nil
          end

          # 在 (left, top) 画卡片，宽高由调用方给定（已按可用区收敛）
          def draw(grid : Grid, state : ConsoleState, card : ::Sebas::Admin::TUI::ApprovalCard,
                   left : Int32, top : Int32, box_width : Int32, box_height : Int32) : Nil
            return if box_width < 4 || box_height < 2
            grid.border(left, top, box_width, box_height)
            lines = body_lines(state, card)
            # 边框内可用宽度 = 总宽 - 两条边框 - 左右内边距
            inner = [box_width - 2 - (PADDING * 2), 1].max
            max_rows = box_height - 2
            lines.first(max_rows).each_with_index do |text, offset|
              row = top + 1 + offset
              break if row >= grid.height
              # 先把边框内整段刷白，避免旧内容（尤其是宽字素的右半格）透出来
              grid.blank(left + 1, row, [box_width - 2, 0].max)
              column = left + 1 + PADDING
              grid.put(column, row, Text.truncate(text, inner), tone_for(offset, lines.size))
            end
          end

          # 卡片正文（行数决定卡片高度）
          def body_lines(state : ConsoleState, card : ::Sebas::Admin::TUI::ApprovalCard) : Array(String)
            [
              "审批请求 #{state.approval_index + 1}/#{state.approvals.size}",
              "工具：#{card.tool}",
              "参数：#{card.args}",
              "时限：#{card.deadline}",
              card.approve_allowed ? "y 批准 · n 拒绝 · Esc 稍后 · ↑↓ 切换" : "参数展示不全，仅可拒绝 · n 拒绝 · Esc 稍后",
            ]
          end

          # 卡片整体配色：抬头「审批」，正文默认色，末行提示次要色
          def tone_for(row : Int32, total : Int32) : Backdrop::Tone
            return Backdrop::Tone::Approval if row.zero?
            return Backdrop::Tone::Muted if row == total - 1
            Backdrop::Tone::Default
          end
        end
      end
    end
  end
end
