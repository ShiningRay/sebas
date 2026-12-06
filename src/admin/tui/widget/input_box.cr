require "./text"
require "../console_state"

# 输入框 widget（M7.8-WP2 #581）：上边框 + 输入行 + 提示行，共三行。
#
# 提示行的键位说明与只读文案来自既有语义（M6.5-WP5 #268），本卡不改文案，
# 只把它收进 widget 并给提示行一个「次要」配色。
module Sebas
  module Admin
    module TUI
      module Widget
        module InputBox
          extend self

          HEIGHT = 3

          # 返回恰好三行（上边框 / 输入行 / 提示行），宽度均为 width
          def render(state : ConsoleState, width : Int32) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if width <= 0
            [
              Backdrop::Line.tone(Glyph::HORIZONTAL * width, Backdrop::Tone::Border),
              input_line(state, width),
              hint_line(state, width),
            ]
          end

          private def input_line(state : ConsoleState, width : Int32) : Backdrop::Line
            editable = state.input_editable?
            prompt = editable ? "> " : "  只读："
            tone = editable ? Backdrop::Tone::Accent : Backdrop::Tone::Readonly
            body = Text.truncate("#{prompt}#{state.input}", width)
            line = Backdrop::Line.tone(Text.pad(body, width), Backdrop::Tone::Default)
            prompt_width = [Text.display_width(prompt), width].min
            spans = [] of Backdrop::Span
            spans << Backdrop::Span.new(0, prompt_width, tone) if prompt_width > 0
            Backdrop::Line.new(line.text, spans)
          end

          private def hint_line(state : ConsoleState, width : Int32) : Backdrop::Line
            hint = hint(state)
            Backdrop::Line.tone(Text.fit(hint, width).text, Backdrop::Tone::Muted)
          end

          # Ctrl-E 打开事件尾栏时把最近一条事件显示在提示行，否则显示键位提示
          def hint(state : ConsoleState) : String
            if state.show_events?
              latest = state.events.last?
              return " 事件尾栏：暂无事件（Ctrl-E 收起）" if latest.nil?
              return " 事件尾栏：#{latest}（Ctrl-E 收起）"
            end
            if state.readonly?
              " 只读：↑↓ 选会话 · Ctrl-A 归档分区 · q 退出"
            else
              " Enter 发送 · Ctrl-C 清空 · q 退出 · ↑↓ 选会话 · PgUp/PgDn 翻页"
            end
          end
        end
      end
    end
  end
end
