require "./box"
require "./layout"
require "./text"
require "../agent_wizard"

# New Agent 向导模态（M7.3-WP6 #434，契约 §3.7）。
#
# 只负责画：两步、模板列表、ID 与可选字段的草稿、错误行。按键与请求往返
# 在 app 层——与日终对话框同一套口径，`rect` 与 `body_lines` 共用，避免
# 渲染与点击的行号漂移。
module Sebas
  module Admin
    module TUI
      module Widget
        module AgentWizardDialog
          extend self

          MAX_WIDTH     = 82
          MIN_WIDTH     = 40
          PADDING       =  1
          TEMPLATE_ROWS = 10

          def rect(state : ConsoleState, grid_width : Int32, grid_height : Int32,
                   sidebar : Int32, main : Int32) : {Int32, Int32, Int32, Int32}
            wizard = state.wizard
            return {0, 0, 0, 0} if wizard.nil?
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
              grid.put(left + 1 + PADDING, row, Text.truncate(text, inner), tone_for(state, offset, lines.size))
            end
          end

          # 正文行：行数决定框高。第二步只在展开或已有草稿时列可选字段。
          def body_lines(state : ConsoleState) : Array(String)
            wizard = state.wizard
            return [] of String if wizard.nil?
            lines = ["New Agent · 步骤 #{wizard.step.index}/2 #{wizard.step.label}"]
            if wizard.step.template?
              lines.concat(template_lines(wizard))
              lines << "[Enter] 下一步 · ↑↓ 选择 · [Esc] 取消"
            else
              lines << "模板：#{wizard.template || "（未选择）"}"
              lines.concat(identity_lines(wizard))
              lines << "错误：#{wizard.error}" if wizard.error
              lines << (wizard.expanded? ? "[Enter] 创建 · Tab 换字段 · Esc 返回上一步" : "[Enter] 创建 · Tab 展开可选字段 · Esc 返回上一步")
            end
            lines
          end

          # 模板列表：窗口化显示，光标不离开可见区（列表可能比框高）
          def template_lines(wizard : AgentWizard) : Array(String)
            return ["模板来自模板库 templates/（或以现有 Agent 为原型克隆）", "（模板库为空，请先放置模板或选择现有 Agent）"] of String if wizard.templates.empty?
            lines = ["模板来自模板库 templates/（或以现有 Agent 为原型克隆）"]
            start = window_start(wizard.cursor, wizard.templates.size)
            wizard.templates[start, TEMPLATE_ROWS]?.try do |window|
              window.each_with_index do |name, offset|
                marker = start + offset == wizard.cursor ? "▸ " : "  "
                lines << "#{marker}#{name}"
              end
            end
            lines
          end

          def identity_lines(wizard : AgentWizard) : Array(String)
            lines = [field_line(wizard, WizardField::Id)]
            if wizard.expanded?
              lines << field_line(wizard, WizardField::DisplayName)
              lines << field_line(wizard, WizardField::Model)
              lines << field_line(wizard, WizardField::Tags)
            else
              # 收起时也展示已填的草稿：避免「输进去的东西忽然不见了」
              draft = optional_draft(wizard)
              lines << "可选字段：#{draft}（Tab 展开）" unless draft.empty?
            end
            lines
          end

          private def optional_draft(wizard : AgentWizard) : String
            parts = [] of String
            [WizardField::DisplayName, WizardField::Model, WizardField::Tags].each do |field|
              value = wizard.text(field)
              parts << "#{field.label}=#{value}" unless value.empty?
            end
            parts.join(" · ")
          end

          private def field_line(wizard : AgentWizard, field : WizardField) : String
            marker = wizard.focus == field ? "▸ " : "  "
            caret = wizard.focus == field ? "▏" : ""
            "#{marker}#{field.label}：> #{wizard.text(field)}#{caret}"
          end

          private def window_start(cursor : Int32, total : Int32) : Int32
            return 0 if total <= TEMPLATE_ROWS
            (cursor - TEMPLATE_ROWS + 1).clamp(0, total - TEMPLATE_ROWS)
          end

          private def tone_for(state : ConsoleState, offset : Int32, total : Int32) : Backdrop::Tone
            line = body_lines(state)[offset]?
            return Backdrop::Tone::Default if line.nil?
            return Backdrop::Tone::Error if line.starts_with?("错误：")
            return Backdrop::Tone::Border if offset.zero?
            return Backdrop::Tone::Muted if offset == total - 1
            Backdrop::Tone::Default
          end
        end
      end
    end
  end
end
