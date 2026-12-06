require "termisu"

# 逻辑行与语义色（M7.8-WP2 #581）。
#
# 分工：widget 层只说「这一段是什么语义」（边框/选中/只读/审批/错误），
# 具体颜色值与 ANSI 序列由底座决定。这样：
#
# - spec 断文本：`Render.lines` 只返回纯文本，永不含 ANSI；
# - 配色可关：非 TTY 与 `TERM=dumb` 时底座把语义色解析为 nil，输出纯文本；
# - widget 层不依赖 termisu 的颜色类型，只依赖这里的 `Tone` 枚举。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 语义色。新增语义先加在这里，再由 `Palette` 映射到具体颜色。
        enum Tone
          Default
          Border
          Selected
          Readonly
          Approval
          Error
          Muted
          Accent
        end

        # 字重/字形（与语义色正交：markdown 的粗体、斜体、代码块都靠它）
        enum Emphasis
          None
          Bold
          Italic
        end

        # `[start, stop)` 显示列区间上的语义色与字形
        record Span, start : Int32, stop : Int32, tone : Tone,
          emphasis : Emphasis = Emphasis::None do
          def overlap?(from : Int32, to : Int32) : Bool
            start < to && stop > from
          end
        end

        # 一行逻辑行：纯文本 + 若干语义色区间。区间按显示列（非字节、非字符）计。
        struct Line
          getter text : String
          getter spans : Array(Span)

          def initialize(@text : String, @spans : Array(Span) = [] of Span)
          end

          def self.plain(text : String) : Line
            new(text)
          end

          # 整行一个语义色
          def self.tone(text : String, tone : Tone) : Line
            styled(text, tone)
          end

          # 整行一个语义色 + 字形
          def self.styled(text : String, tone : Tone = Tone::Default,
                          emphasis : Emphasis = Emphasis::None) : Line
            width = self.width(text)
            return new(text) if width <= 0
            new(text, [Span.new(0, width, tone, emphasis)])
          end

          def empty? : Bool
            @text.empty?
          end

          # 文本显示宽度（逐字素簇：整串传给 UnicodeWidth 会被饱和成 2）
          def self.width(text : String) : Int32
            total = 0
            text.each_grapheme { |grapheme| total += Termisu::UnicodeWidth.grapheme_width(grapheme.to_s).to_i }
            total
          end

          # 取某一列的语义色（无覆盖则为 Default）
          def tone_at(column : Int32) : Tone
            @spans.each do |span|
              return span.tone if column >= span.start && column < span.stop
            end
            Tone::Default
          end

          # 取某一列的字形（无覆盖则为 None）
          def emphasis_at(column : Int32) : Emphasis
            @spans.each do |span|
              return span.emphasis if column >= span.start && column < span.stop
            end
            Emphasis::None
          end
        end

        # 语义色到 termisu 颜色的映射。`enabled?` 为假时一律返回 nil，
        # 后端据此输出无 ANSI 的纯文本（配色可关的唯一落点）。
        module Palette
          extend self

          def color(tone : Tone, enabled : Bool) : Termisu::Color?
            return unless enabled
            case tone
            in Tone::Default  then nil
            in Tone::Border   then Termisu::Color.ansi256(240)
            in Tone::Selected then Termisu::Color.ansi256(39)
            in Tone::Readonly then Termisu::Color.ansi256(244)
            in Tone::Approval then Termisu::Color.ansi256(214)
            in Tone::Error    then Termisu::Color.ansi256(203)
            in Tone::Muted    then Termisu::Color.ansi256(245)
            in Tone::Accent   then Termisu::Color.ansi256(114)
            end
          end
        end

        # 配色开关：只有「真实终端 + 正常 TERM」才开。无头/管道/`TERM=dumb`
        # 一律纯文本，避免把 ANSI 落进日志或 `| cat` 的产物。
        module Theme
          extend self

          def colors?(terminal : Bool, term : String? = ENV["TERM"]?) : Bool
            return false unless terminal
            value = term
            return false if value.nil? || value.empty? || value == "dumb"
            true
          end
        end
      end
    end
  end
end
