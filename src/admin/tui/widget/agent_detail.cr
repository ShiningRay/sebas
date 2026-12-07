require "./box"
require "./layout"
require "./text"
require "../console_state"
require "../agent_editor"

# Agent Tab 主区的顶部区块（M7.3-WP3 #431，契约 §3.3）：
# 元数据区 + 该 Agent 的 Session 列表；其下才是对话流（对话流仍由 Transcript 画）。
#
# 两条如实不编造的边界：
# - `agents.list` 当前只回 id/display_name/model/category/tags，**没有** persona_file
#   与 skills。这里显式写「未暴露」而不是留空或猜一个路径；编辑时 persona_file
#   显示草稿值（那才是用户正在设置的）。
# - Session 列表按 `agent:<id>:` 前缀过滤，分区（Active/Fork/Archived）、Fork 缩进
#   与 Archived 折叠沿用 #413 的同一份 `SessionEntry`，不另建状态词。
module Sebas
  module Admin
    module TUI
      module Widget
        # 元数据区里的一行会话：行号（区块内 0 基）与会话键（鼠标命中用）
        record DetailSlot, row : Int32, session_key : String

        module AgentDetail
          extend self

          # 元数据固定行数：名字行 + 分隔线 + persona + model + tags + skills
          META_LINES = 6

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            build(state, width, height).first
          end

          # 渲染行 + 会话行号映射（唯一布局口径，鼠标命中读同一份）
          def build(state : ConsoleState, width : Int32, height : Int32) : {Array(Backdrop::Line), Array(DetailSlot)}
            return {Array(Backdrop::Line).new, Array(DetailSlot).new} if width <= 0 || height <= 0
            grid = Grid.new(width, height)
            slots = Array(DetailSlot).new
            row = draw_meta(grid, state, width, height)
            draw_sessions(grid, state, width, height, row, slots) if row < height
            {grid.rich_lines, slots}
          end

          # 元数据区要占多少行：放得下就带上 Session 列表，但至少给对话流留 3 行。
          def height_for(state : ConsoleState, body_height : Int32) : Int32
            return body_height if body_height <= META_LINES
            sessions = state.selected_agent_sessions.size
            wanted = META_LINES + 2 + sessions
            limit = body_height - 3
            result = wanted < limit ? wanted : limit
            result < META_LINES ? META_LINES : result
          end

          private def draw_meta(grid : Grid, state : ConsoleState, width : Int32, height : Int32) : Int32
            agent = state.selected_agent
            return 0 if agent.nil?
            editor = state.agent_editor
            # 编辑时标题跟随草稿：display_name 没有单独一行，不跟就会「打了字却看不见」
            name = editor.try(&.value(AgentField::DisplayName)) || agent.display_name
            title = agent.category.empty? ? name : "#{name} · #{agent.category}"
            focused_name = !editor.nil? && editor.focused_field.display_name?
            row = put(grid, 0, " #{title}#{focused_name ? "▏" : ""}",
              focused_name ? Backdrop::Tone::Selected : Backdrop::Tone::Border, width, height)
            row = put(grid, row, " " + Glyph::HORIZONTAL * [width - 1, 0].max, Backdrop::Tone::Border, width, height)
            row = put_field(grid, row, "persona:", persona_text(agent, editor), width, height, editor,
              AgentField::PersonaFile)
            row = put_field(grid, row, "model:", editor.try(&.value(AgentField::Model)) || agent.model, width,
              height, editor, AgentField::Model)
            row = put_field(grid, row, "tags:", tags_text(editor.try(&.value(AgentField::Tags)) || agent.tags.join(",")),
              width, height, editor, AgentField::Tags)
            # skills 不在 agents.list 回执里：如实标注，不拿 tags 冒充
            put(grid, row, " skills:   未暴露（agents.list 未返回）", Backdrop::Tone::Muted, width, height)
          end

          private def persona_text(agent : AgentEntry, editor : AgentEditor?) : String
            return "未暴露（agents.list 未返回，Ctrl-E 可设置）" if editor.nil?
            value = editor.value(AgentField::PersonaFile)
            value.empty? ? "（留空＝不改）" : value
          end

          private def tags_text(raw : String) : String
            tags = raw.split(',').map(&.strip).reject(&.empty?)
            tags.empty? ? "（无）" : tags.join(" / ")
          end

          # 一行元数据：焦点字段前置 ▸，编辑时用选中色
          private def put_field(grid : Grid, row : Int32, label : String, value : String,
                                width : Int32, height : Int32, editor : AgentEditor?,
                                field : AgentField) : Int32
            focused = !editor.nil? && editor.focused_field == field
            marker = focused ? Glyph::SELECTED : " "
            tone = focused ? Backdrop::Tone::Selected : Backdrop::Tone::Default
            text = " #{marker}#{label.ljust(9)}#{value}#{focused ? "▏" : ""}"
            put(grid, row, text, tone, width, height)
          end

          private def draw_sessions(grid : Grid, state : ConsoleState, width : Int32, height : Int32,
                                    row : Int32, slots : Array(DetailSlot)) : Int32
            sessions = state.selected_agent_sessions
            row = put(grid, row, "", Backdrop::Tone::Default, width, height)
            return row if row >= height
            row = put(grid, row, " Sessions (#{sessions.size})", Backdrop::Tone::Muted, width, height)
            return row if sessions.empty?
            selected = state.selected_key
            SessionSection.each do |section|
              break if row >= height
              members = sessions.select { |entry| entry.section == section }
              next if members.empty?
              collapsed = section.archived? && state.archived_collapsed?
              row = put(grid, row, " #{section_title(section, members.size, collapsed)}",
                Backdrop::Tone::Muted, width, height)
              next if collapsed
              members.each do |entry|
                break if row >= height
                active = entry.session_key == selected
                marker = active ? Glyph::SELECTED : " "
                tone = active ? Backdrop::Tone::Selected : Backdrop::Tone::Default
                label = entry.section.fork? ? "  #{Glyph::VERTICAL} #{entry.label}" : entry.label
                slots << DetailSlot.new(row, entry.session_key) unless collapsed
                row = put(grid, row, " #{marker}#{label}#{suffix(entry)}", tone, width, height)
              end
            end
            row
          end

          private def section_title(section : SessionSection, count : Int32, collapsed : Bool) : String
            title = "#{section.title} (#{count})"
            collapsed ? "#{title} · Ctrl-A" : title
          end

          def suffix(entry : SessionEntry) : String
            return " · member #{entry.member}" if entry.section.fork? && entry.member
            return " (dormant)" if entry.status == "dormant"
            ""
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
