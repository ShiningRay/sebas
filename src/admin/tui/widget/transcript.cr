require "./box"
require "./text"
require "./markdown"
require "../console_state"

# 对话流 widget（M7.8-WP2 #581）。
#
# 首行是会话键，其后是横幅（归档/分身/休眠/只读原因），再往下是折行后的
# 对话流与滚动视口。横幅文案与「不编造服务端没有的字段」的约束来自
# M6.7-WP4 #413，本次只把它搬进 widget，不改语义。
module Sebas
  module Admin
    module TUI
      module Widget
        module Transcript
          extend self

          def render(state : ConsoleState, width : Int32, height : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if width <= 0 || height <= 0
            grid = Grid.new(width, height)
            entry = state.selected
            row = 0
            grid.put(0, row, Text.truncate(" #{entry.try(&.session_key) || "-"}", width), Backdrop::Tone::Border)
            row += 1
            banner_lines(state, entry, width).each do |line|
              break if row >= height
              grid.put(0, row, Text.truncate(line, width), banner_tone(entry, state))
              row += 1
            end
            body_height = [height - row, 1].max
            wrapped = wrapped_transcript(state, [width - 1, 1].max)
            max_offset = [wrapped.size - body_height, 0].max
            offset = (max_offset - state.scroll).clamp(0, max_offset)
            visible = wrapped[offset, body_height]? || Array(Backdrop::Line).new
            visible.each do |line|
              break if row >= height
              place(grid, line, row, width)
              row += 1
            end
            grid.rich_lines
          end

          # 主区横幅（#413）：归档 / 分身 / 休眠三种只读与半只读状态必须一眼可辨，
          # 并且不编造服务端没有的字段（归档时刻与父会话键都可缺）。
          def banner_lines(state : ConsoleState, entry : SessionEntry?, width : Int32) : Array(String)
            return [] of String if entry.nil?
            key = entry.session_key
            if entry.section.archived?
              return [
                " [ARCHIVED] 归档会话 · 只读",
                " 会话：#{key}",
                " 归档时刻：#{state.archived_observed(key)}",
                " 来源：#{state.archived_source(key)}",
              ]
            end
            if entry.section.fork?
              parts = ConsoleState.fork_parts(key)
              fork_id = entry.fork_id || parts.try(&.[0]) || "?"
              member = entry.member || parts.try(&.[1]) || "?"
              return [
                " [FORK] 运行中的分身 · 输入禁用",
                " fork_id：#{fork_id} · member：#{member}",
                " 父会话：服务端未向客户端暴露（Ctrl-P 回到上一次的非分身上游会话）",
              ]
            end
            if entry.status == "dormant"
              lines = [" [DORMANT] 休眠会话 · 仍可发送（发送会刷新 last_active_at）"]
              lines << " #{state.readonly_reason}" if state.readonly?
              return lines
            end
            reason = state.readonly_reason
            return [] of String if reason.nil?
            [" #{reason}"]
          end

          # 横幅配色：归档/分身/休眠/只读统一走「只读」语义色
          def banner_tone(entry : SessionEntry?, state : ConsoleState) : Backdrop::Tone
            return Backdrop::Tone::Readonly if entry.nil?
            return Backdrop::Tone::Readonly if entry.section.archived? || entry.section.fork?
            return Backdrop::Tone::Readonly if entry.status == "dormant" || state.readonly?
            Backdrop::Tone::Muted
          end

          # 折行后的对话流。agent 回复走 markdown 渲染（#582），其它角色保持
          # 字面文本——工具输出里的 `*` `#` 不应被当成语法。
          def wrapped_transcript(state : ConsoleState, width : Int32) : Array(Backdrop::Line)
            lines = Array(Backdrop::Line).new
            state.entries.each do |entry|
              prefix = "[#{entry.role}] "
              prefix_width = Text.display_width(prefix)
              if entry.role == "agent"
                lines.concat(Markdown.render(Markdown.parse(entry.content), width,
                  prefix: prefix, hanging: prefix_width))
              else
                Text.wrap(prefix + entry.content, width).each_with_index do |chunk, index|
                  lines << Backdrop::Line.plain(index.zero? ? chunk : (" " * prefix_width) + chunk)
                end
              end
            end
            lines << Backdrop::Line.plain("（暂无对话历史）") if lines.empty?
            lines
          end

          # 贴一行富文本：前置 1 列空格、按宽度截断，语义色与字形同步落格
          private def place(grid : Grid, line : Backdrop::Line, row : Int32, width : Int32) : Nil
            fitted = Text.truncate(Text.shift(line, 1), width)
            grid.put(0, row, fitted.text)
            fitted.spans.each do |span|
              (span.start...span.stop).each do |column|
                next if column.negative? || column >= width
                grid.set_tone(column, row, span.tone)
                grid.set_emphasis(column, row, span.emphasis)
              end
            end
          end
        end
      end
    end
  end
end
