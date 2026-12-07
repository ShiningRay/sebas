require "./box"
require "./layout"
require "./text"
require "../console_state"

# 左栏 Agent 列表 widget（M7.3-WP2 #430）。
#
# 与 `SessionList` 的分工：本 widget 列的是 `agents.list` 里的 Agent（身份+
# 聚合状态），Session 平铺退到 Agent Tab 主区（WP3）。数据、状态聚合与排序
# 都在 `AgentRoster`/`ConsoleState#agents=` 里定过，本层只排版。
#
# `slots` 是唯一布局口径：渲染与鼠标命中都读它，避免两份行号推算漂移。
module Sebas
  module Admin
    module TUI
      module Widget
        # 列表中的一行：行号（列表内 0 基）、渲染行、以及可选关联的 agent
        record AgentSlot, row : Int32, line : Backdrop::Line, agent : Sebas::Admin::TUI::AgentEntry?

        module AgentList
          extend self

          TITLE     = " Agents"
          NEW_AGENT = " + New Agent (Ctrl-N)"

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            slots(state, width, height).map(&.line)
          end

          def slots(state : ConsoleState, width : Int32, height : Int32) : Array(AgentSlot)
            return Array(AgentSlot).new if width <= 0 || height <= 0
            result = Array(AgentSlot).new
            row = push(result, 0, TITLE, Backdrop::Tone::Border, width, height)
            if state.agents.empty?
              row = push(result, row, "  (no agents)", Backdrop::Tone::Muted, width, height)
            else
              selected = state.selected_agent_id
              state.agents.each do |agent|
                break if row >= height
                active = agent.agent_id == selected
                marker = active ? Glyph::SELECTED : " "
                tone = active ? Backdrop::Tone::Selected : Backdrop::Tone::Default
                row = push(result, row, " #{marker}#{line_for(agent)}", tone, width, height, agent)
              end
            end
            # 预设入口固定在底部：列表没占满时留一行给 Ctrl-N
            footer = height - 1
            if footer >= row
              footer_line = Text.fit(Backdrop::Line.tone(NEW_AGENT, Backdrop::Tone::Muted), width)
              result << AgentSlot.new(footer, footer_line, nil)
            end
            result
          end

          # 条目：显示名 + 状态徽标 + 首个 tag（契约 §3.2）
          def line_for(agent : AgentEntry) : String
            name = agent.display_name.empty? ? agent.agent_id : agent.display_name
            text = "#{name} (#{agent.status.label})"
            return text if agent.tags.empty?
            "#{text} · #{agent.tags.first}"
          end

          private def push(result : Array(AgentSlot), row : Int32, text : String,
                           tone : Backdrop::Tone, width : Int32, height : Int32,
                           agent : AgentEntry? = nil) : Int32
            return row if row.negative? || row >= height
            line = Text.fit(Backdrop::Line.tone(text, tone), width)
            result << AgentSlot.new(row, line, agent)
            row + 1
          end
        end
      end
    end
  end
end
