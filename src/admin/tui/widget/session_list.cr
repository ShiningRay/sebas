require "./box"
require "./layout"
require "../console_state"

# 左栏会话列表 widget（M7.8-WP2 #581）。
#
# 三分区（Active / Fork running / Archived）按顺序折叠渲染：分区标题带计数，
# 选中项前置标记，条目后缀由 ConsoleState 数据决定（本层只做排版，不从状态
# 推断服务端没有的字段）。
module Sebas
  module Admin
    module TUI
      module Widget
        module SessionList
          extend self

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if width <= 0
            grid = Grid.new(width, height)
            rows = put_row(grid, 0, " Sessions", Backdrop::Tone::Border)
            SessionSection.each do |section|
              break if rows >= height
              rows = render_section(grid, state, section, rows, height)
            end
            put_row(grid, rows, "  (no sessions)", Backdrop::Tone::Muted) if state.sessions.empty?
            grid.rich_lines
          end

          # 一个分区：标题 + （未折叠时）条目；分区为空时不占行
          private def render_section(grid : Grid, state : ConsoleState, section : SessionSection,
                                     rows : Int32, height : Int32) : Int32
            count = state.section_count(section)
            return rows if count.zero?
            collapsed = section.archived? && state.archived_collapsed?
            rows = put_row(grid, rows, " #{section_glyph(section, collapsed)}#{section_title(section, count, collapsed)}",
              Backdrop::Tone::Muted)
            return rows if collapsed
            render_entries(grid, state, section, rows, height)
          end

          # 分区内的条目行（选中项换标记与配色）
          private def render_entries(grid : Grid, state : ConsoleState, section : SessionSection,
                                     rows : Int32, height : Int32) : Int32
            selected = state.selected_key
            state.sessions.each do |entry|
              break if rows >= height
              next unless entry.section == section
              active = entry.session_key == selected
              marker = active ? Glyph::SELECTED : " "
              tone = active ? Backdrop::Tone::Selected : Backdrop::Tone::Default
              rows = put_row(grid, rows, " #{marker}#{entry.label}#{suffix(entry)}", tone)
            end
            rows
          end

          private def section_glyph(section : SessionSection, collapsed : Bool) : String
            return Glyph::HORIZONTAL unless section.archived?
            collapsed ? Glyph::COLLAPSED : Glyph::EXPANDED
          end

          private def section_title(section : SessionSection, count : Int32, collapsed : Bool) : String
            collapsed ? "#{section.title} (#{count} · Ctrl-A)" : "#{section.title} (#{count})"
          end

          def suffix(entry : SessionEntry) : String
            return " · member #{entry.member}" if entry.section.fork? && entry.member
            return " (dormant)" if entry.status == "dormant"
            ""
          end

          private def put_row(grid : Grid, row : Int32, text : String,
                              tone : Backdrop::Tone = Backdrop::Tone::Default) : Int32
            return row if row.negative? || row >= grid.height
            grid.put(0, row, text, tone)
            row + 1
          end
        end
      end
    end
  end
end
