require "./text"

# 边框规范（M7.8-WP2 #581）。
#
# 全界面只用**一套**边框字符与内边距，替代旧的 `overlay_text` 按显示列
# 切片拼贴——后者要在字符串上重新数格子，遇到宽字素就错位。
#
# 做法：把界面切成字符网格，先 `put` 文本、再 `border` 描边。网格单元是
# 「一个显示列」，宽 2 的字素在右邻格放 continuation 占位（空串），输出时
# 跳过——这样边框绝不会压在半个汉字上。
module Sebas
  module Admin
    module TUI
      module Widget
        # 边框字符集
        module Glyph
          extend self

          HORIZONTAL   = "─"
          VERTICAL     = "│"
          TOP_LEFT     = "┌"
          TOP_RIGHT    = "┐"
          BOTTOM_LEFT  = "└"
          BOTTOM_RIGHT = "┘"
          TEE_LEFT     = "├"
          TEE_RIGHT    = "┤"
          TEE_TOP      = "┬"
          TEE_BOTTOM   = "┴"
          CROSS        = "┼"
          ELLIPSIS     = "…"
          GUTTER       = "│" # 左右分栏之间的竖线
          SELECTED     = "▸"
          COLLAPSED    = "▸"
          EXPANDED     = "▾"
        end

        # 字符网格：每格一个显示列，宽字素 + 其 continuation 共同占两格。
        class Grid
          getter width : Int32
          getter height : Int32

          @cells : Array(Array(Backdrop::Line))
          @tones : Array(Array(Backdrop::Tone))
          @emphases : Array(Array(Backdrop::Emphasis))

          def initialize(@width : Int32, @height : Int32)
            @cells = Array.new(@height) { Array.new(@width) { Backdrop::Line.plain(" ") } }
            @tones = Array.new(@height) { Array.new(@width) { Backdrop::Tone::Default } }
            @emphases = Array.new(@height) { Array.new(@width) { Backdrop::Emphasis::None } }
          end

          # 在 (column, row) 起写一行文本，超宽截断；返回实际占用的列数
          def put(column : Int32, row : Int32, text : String,
                  tone : Backdrop::Tone = Backdrop::Tone::Default,
                  emphasis : Backdrop::Emphasis = Backdrop::Emphasis::None) : Int32
            return 0 if row.negative? || row >= @height
            used = 0
            pos = column
            text.each_grapheme do |grapheme|
              grapheme_text = grapheme.to_s
              size = Text.width_of(grapheme_text)
              break if pos + size > @width
              next if size <= 0
              break if pos < 0
              # 覆盖到的格若是某个宽字素的右半格，把它的左半格退化成空格，
              # 否则半个汉字会留在新内容下方（#581 审批卡片压宽字时踩到过）
              erase_orphan(left_cell: pos, row: row)
              @cells[row][pos] = Backdrop::Line.plain(grapheme_text)
              @tones[row][pos] = tone
              @emphases[row][pos] = emphasis
              if size > 1
                (1...size).each do |offset|
                  if pos + offset < @width
                    @cells[row][pos + offset] = Backdrop::Line.plain("")
                    @tones[row][pos + offset] = tone
                    @emphases[row][pos + offset] = emphasis
                  end
                end
              end
              pos += size
              used += size
            end
            used
          end

          # 用 text 铺满 [column, column + count) 的显示列
          def fill(column : Int32, row : Int32, count : Int32, text : String,
                   tone : Backdrop::Tone = Backdrop::Tone::Default,
                   emphasis : Backdrop::Emphasis = Backdrop::Emphasis::None) : Nil
            count.times do |offset|
              target = column + offset
              next if target.negative? || target >= @width
              put(target, row, text, tone, emphasis)
            end
          end

          def tone_at(column : Int32, row : Int32) : Backdrop::Tone
            return Backdrop::Tone::Default if row.negative? || row >= @height
            return Backdrop::Tone::Default if column.negative? || column >= @width
            @tones[row][column]
          end

          # 直接改某格的语义色（供行内 span 覆盖用）
          def set_tone(column : Int32, row : Int32, tone : Backdrop::Tone) : Nil
            return unless in_bounds?(column, row)
            @tones[row][column] = tone
          end

          # 直接改某格的字形（粗体/斜体）
          def set_emphasis(column : Int32, row : Int32, emphasis : Backdrop::Emphasis) : Nil
            return unless in_bounds?(column, row)
            @emphases[row][column] = emphasis
          end

          # 画矩形边框（含四角），内部区域不动
          def border(left : Int32, top : Int32, box_width : Int32, box_height : Int32,
                     tone : Backdrop::Tone = Backdrop::Tone::Border) : Nil
            return if box_width < 2 || box_height < 2
            right = left + box_width - 1
            bottom = top + box_height - 1
            put(left, top, Glyph::TOP_LEFT, tone)
            fill(left + 1, top, box_width - 2, Glyph::HORIZONTAL, tone)
            put(right, top, Glyph::TOP_RIGHT, tone)
            put(left, bottom, Glyph::BOTTOM_LEFT, tone)
            fill(left + 1, bottom, box_width - 2, Glyph::HORIZONTAL, tone)
            put(right, bottom, Glyph::BOTTOM_RIGHT, tone)
            (top + 1...bottom).each do |row|
              put(left, row, Glyph::VERTICAL, tone)
              put(right, row, Glyph::VERTICAL, tone)
            end
          end

          # 逐行成文本（continuation 空串自然被跳过）
          def lines : Array(String)
            @cells.map do |row|
              builder = String::Builder.new
              row.each { |cell| builder << cell.text }
              builder.to_s
            end
          end

          # 逐行成逻辑行：把连续的语义色列压成区间
          def rich_lines : Array(Backdrop::Line)
            @cells.map_with_index do |row, index|
              text = String::Builder.new
              row.each { |cell| text << cell.text }
              Backdrop::Line.new(text.to_s, spans_for(@tones[index], @emphases[index]))
            end
          end

          # 若 (column, row) 是宽字素的 continuation 格，把其左邻格清成空格
          private def erase_orphan(*, left_cell : Int32, row : Int32) : Nil
            return if left_cell <= 0
            return unless @cells[row][left_cell].text.empty?
            owner = @cells[row][left_cell - 1].text
            # 只有左邻确实是「宽字素的左半」才该抹掉；本行已重写过的窄字符不动
            return unless Text.width_of(owner) > 1
            @cells[row][left_cell - 1] = Backdrop::Line.plain(" ")
          end

          # 清空 [column, column + count) 区间
          def blank(column : Int32, row : Int32, count : Int32) : Nil
            fill(column, row, count, " ")
          end

          private def in_bounds?(column : Int32, row : Int32) : Bool
            !row.negative? && row < @height && !column.negative? && column < @width
          end

          # 把连续相同 (语义色, 字形) 的列压成区间；Default+None 的空白不产 span
          private def spans_for(tones : Array(Backdrop::Tone),
                                emphases : Array(Backdrop::Emphasis)) : Array(Backdrop::Span)
            spans = Array(Backdrop::Span).new
            start = 0
            current = tones[0]? || Backdrop::Tone::Default
            current_emphasis = emphases[0]? || Backdrop::Emphasis::None
            tones.each_with_index do |tone, index|
              emphasis = emphases[index]
              next if tone == current && emphasis == current_emphasis
              spans << Backdrop::Span.new(start, index, current, current_emphasis) unless plain?(current, current_emphasis)
              start = index
              current = tone
              current_emphasis = emphasis
            end
            spans << Backdrop::Span.new(start, tones.size, current, current_emphasis) unless plain?(current, current_emphasis)
            spans
          end

          private def plain?(tone : Backdrop::Tone, emphasis : Backdrop::Emphasis) : Bool
            tone.default? && emphasis.none?
          end
        end
      end
    end
  end
end
