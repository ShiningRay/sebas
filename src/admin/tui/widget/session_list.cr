require "./box"
require "./layout"
require "./text"
require "../console_state"

# 左栏会话列表 widget（M7.8-WP2 #581；WP4 #583 增加命中区域）。
#
# 三分区（Active / Fork running / Archived）按顺序折叠渲染：分区标题带计数，
# 选中项前置标记，条目后缀由 ConsoleState 数据决定（本层只做排版，不从状态
# 推断服务端没有的字段）。
#
# `slots` 是唯一布局口径：渲染与鼠标命中都读它，避免两份行号推算漂移。
module Sebas
  module Admin
    module TUI
      module Widget
        # 列表中的一行：行号（列表内 0 基）、渲染行、以及可选关联的会话条目
        record Slot, row : Int32, line : Backdrop::Line, entry : Sebas::Admin::TUI::SessionEntry?

        module SessionList
          extend self

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            slots(state, width, height).map(&.line)
          end

          def slots(state : ConsoleState, width : Int32, height : Int32) : Array(Slot)
            return Array(Slot).new if width <= 0 || height <= 0
            result = Array(Slot).new
            row = 0
            row = push(result, row, " Sessions", Backdrop::Tone::Border, width, height)
            SessionSection.each do |section|
              break if row >= height
              row = render_section(result, state, section, row, width, height)
            end
            if state.sessions.empty?
              push(result, row, "  (no sessions)", Backdrop::Tone::Muted, width, height)
            end
            result
          end

          # 一个分区：标题 + （未折叠时）条目；分区为空时不占行
          private def render_section(result : Array(Slot), state : ConsoleState, section : SessionSection,
                                     row : Int32, width : Int32, height : Int32) : Int32
            count = state.section_count(section)
            return row if count.zero?
            collapsed = section.archived? && state.archived_collapsed?
            title = " #{section_glyph(section, collapsed)}#{section_title(section, count, collapsed)}"
            row = push(result, row, title, Backdrop::Tone::Muted, width, height)
            return row if collapsed
            render_entries(result, state, section, row, width, height)
          end

          # 分区内的条目行（选中项换标记与配色）
          private def render_entries(result : Array(Slot), state : ConsoleState, section : SessionSection,
                                     row : Int32, width : Int32, height : Int32) : Int32
            selected = state.selected_key
            state.sessions.each do |entry|
              break if row >= height
              next unless entry.section == section
              active = entry.session_key == selected
              marker = active ? Glyph::SELECTED : " "
              tone = active ? Backdrop::Tone::Selected : Backdrop::Tone::Default
              row = push(result, row, " #{marker}#{entry.label}#{suffix(entry)}", tone, width, height, entry)
            end
            row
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

          private def push(result : Array(Slot), row : Int32, text : String,
                           tone : Backdrop::Tone, width : Int32, height : Int32,
                           entry : SessionEntry? = nil) : Int32
            return row if row.negative? || row >= height
            line = Text.fit(Backdrop::Line.tone(text, tone), width)
            result << Slot.new(row, line, entry)
            row + 1
          end
        end
      end
    end
  end
end
