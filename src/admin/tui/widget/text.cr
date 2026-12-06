require "../backdrop/canvas"
require "../backdrop/line"

# 文本行排版原语（M7.8-WP2 #581）。
#
# 全部按**字素簇 + 显示列**工作，不按字节也不按 `Char`：一个 emoji、一个
# 组合符、一面区域旗帜都可能在字节层面是多个码位，按 `Char` 切会把它们劈开。
# 语义色区间随文本一起被裁剪，不丢不错位。
module Sebas
  module Admin
    module TUI
      module Widget
        module Text
          extend self

          # 单簇宽度
          def width_of(grapheme : String) : Int32
            Backdrop::Canvas.width_of(grapheme)
          end

          # 显示宽度（逐字素簇；整串传入会被 termisu 饱和成 2 列）
          def display_width(text : String) : Int32
            total = 0
            text.each_grapheme { |grapheme| total += width_of(grapheme.to_s) }
            total
          end

          # 截断到 width 显示列，超出时最后一列放省略号；语义色区间同步裁剪
          def truncate(line : Backdrop::Line, width : Int32) : Backdrop::Line
            return Backdrop::Line.plain("") if width <= 0
            return line if display_width(line.text) <= width
            limit = width - 1
            builder = String::Builder.new
            used = 0
            line.text.each_grapheme do |grapheme|
              size = width_of(grapheme.to_s)
              break if used + size > limit
              builder << grapheme
              used += size
            end
            clipped = clip_spans(line.spans, limit + 1)
            Backdrop::Line.new(builder.to_s + Glyph::ELLIPSIS, clipped)
          end

          def truncate(text : String, width : Int32) : String
            truncate(Backdrop::Line.plain(text), width).text
          end

          # 右侧补空格到 width 显示列
          def pad(line : Backdrop::Line, width : Int32) : Backdrop::Line
            missing = width - display_width(line.text)
            missing > 0 ? Backdrop::Line.new(line.text + (" " * missing), line.spans) : line
          end

          def pad(text : String, width : Int32) : String
            pad(Backdrop::Line.plain(text), width).text
          end

          def fit(line : Backdrop::Line, width : Int32) : Backdrop::Line
            pad(truncate(line, width), width)
          end

          def fit(text : String, width : Int32) : Backdrop::Line
            fit(Backdrop::Line.plain(text), width)
          end

          # 按显示宽度折行（单遍拼接，避免长对话流的平方开销）
          def wrap(text : String, width : Int32) : Array(String)
            return [text] if width <= 1
            rows = Array(String).new
            builder = String::Builder.new
            used = 0
            text.each_grapheme do |grapheme|
              size = width_of(grapheme.to_s)
              if used + size > width && used > 0
                rows << builder.to_s
                builder = String::Builder.new
                used = 0
              end
              builder << grapheme
              used += size
            end
            rows << builder.to_s
            rows
          end

          # 左移 columns 列（前置空格），span 同步平移
          def shift(line : Backdrop::Line, columns : Int32) : Backdrop::Line
            return line if columns <= 0
            shifted = line.spans.map do |span|
              Backdrop::Span.new(span.start + columns, span.stop + columns, span.tone, span.emphasis)
            end
            Backdrop::Line.new((" " * columns) + line.text, shifted)
          end

          private def clip_spans(spans : Array(Backdrop::Span), width : Int32) : Array(Backdrop::Span)
            return spans if spans.empty?
            spans.compact_map do |span|
              start = span.start.clamp(0, width)
              stop = span.stop.clamp(0, width)
              stop > start ? Backdrop::Span.new(start, stop, span.tone) : nil
            end
          end
        end
      end
    end
  end
end
