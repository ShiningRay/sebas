require "./box"
require "./text"
require "./highlight"
require "../backdrop/line"

# 规则法 markdown 渲染（M7.8-WP3 #582）。
#
# 解析与渲染分离：`Markdown.parse` 只把文本折成 `Block` 列表（可单测），
# `Markdown.render` 再把块排成带语义色/字形的逻辑行。首版只覆盖四类：
# 标题、粗斜体、有序/无序列表（一层嵌套）、围栏代码块；表格、任务列表、
# HTML、脚注等未覆盖语法一律按字面字符输出，不吞字、不重排。
#
# 代码块高亮走规则法（关键字 / 字符串 / 注释 / 数字四类），不引入 tokenizer
# 依赖；高亮只是语义色，配色关闭时由底座降级成纯文本（见 `Backdrop::Screen`）。
module Sebas
  module Admin
    module TUI
      module Widget
        module Markdown
          extend self

          # 解析出的块类型
          enum Kind
            Paragraph
            Heading
            ListItem
            CodeBlock
          end

          # 行内样式
          enum InlineKind
            Plain
            Bold
            Italic
          end

          record Inline, text : String, kind : InlineKind = InlineKind::Plain

          # 一个块。`level` 用于标题（1..6），`depth` 用于列表嵌套（0/1），
          # `number` 用于有序列表，`language` 用于代码块围栏语言标记。
          struct Block
            getter kind : Kind
            getter level : Int32
            getter depth : Int32
            getter? ordered : Bool
            getter number : Int32
            getter language : String?
            getter inlines : Array(Inline)
            getter code_lines : Array(String)

            def initialize(@kind : Kind, @level : Int32 = 0, @depth : Int32 = 0,
                           @ordered : Bool = false, @number : Int32 = 0,
                           @language : String? = nil,
                           @inlines : Array(Inline) = [] of Inline,
                           @code_lines : Array(String) = [] of String)
            end
          end

          # 渲染用的片段：一段文本 + 语义色 + 字形
          record Segment, text : String, tone : Backdrop::Tone = Backdrop::Tone::Default,
            emphasis : Backdrop::Emphasis = Backdrop::Emphasis::None

          HEADING   = /\A(\#{1,6})\s+(.*)\z/
          UNORDERED = /\A(\s*)[-*+]\s+(.*)\z/
          ORDERED   = /\A(\s*)(\d{1,3})[.)]\s+(.*)\z/
          FENCE     = /\A\s*```(.*)\z/
          TASK_ITEM = /\A\[[ xX]\]\s/

          # ── 解析 ────────────────────────────────────────────────────────────

          # 把 transcript 正文折成块列表；未覆盖语法按字面段落保留。
          def parse(text : String) : Array(Block)
            blocks = Array(Block).new
            lines = text.split('\n')
            index = 0
            while index < lines.size
              line = lines[index]
              if FENCE.match(line)
                index = consume_code(lines, index, blocks)
                next
              end
              if match = HEADING.match(line)
                blocks << Block.new(Kind::Heading, level: match[1].size, inlines: parse_inline(match[2]))
                index += 1
                next
              end
              if line.empty?
                index += 1
                next
              end
              if literal_line?(line)
                blocks << Block.new(Kind::Paragraph, inlines: [Inline.new(line)])
                index += 1
                next
              end
              if item = list_item(line)
                blocks << item
                index += 1
                next
              end
              blocks << Block.new(Kind::Paragraph, inlines: parse_inline(line))
              index += 1
            end
            blocks
          end

          # 围栏代码块：从开围栏行起吃到一个未闭合/闭合处，返回下一行下标。
          private def consume_code(lines : Array(String), index : Int32, blocks : Array(Block)) : Int32
            language = FENCE.match(lines[index]).try(&.[1]).to_s.strip
            language = nil if language.empty?
            code = Array(String).new
            cursor = index + 1
            while cursor < lines.size
              candidate = lines[cursor]
              break if FENCE.match(candidate)
              code << candidate
              cursor += 1
            end
            blocks << Block.new(Kind::CodeBlock, language: language, code_lines: code)
            cursor + 1 # 跳过收尾围栏（未闭合时越过末尾，外层循环自然结束）
          end

          # 有序 / 无序列表项；任务列表项（`- [ ]`）返回 nil，留给字面段落。
          private def list_item(line : String) : Block?
            if match = ORDERED.match(line)
              content = match[3]
              return if TASK_ITEM.match(content)
              return Block.new(Kind::ListItem, ordered: true, number: match[2].to_i,
                depth: depth_of(match[1]), inlines: parse_inline(content))
            end
            if match = UNORDERED.match(line)
              content = match[2]
              return if TASK_ITEM.match(content)
              return Block.new(Kind::ListItem, depth: depth_of(match[1]), inlines: parse_inline(content))
            end
            nil
          end

          # 表格 / HTML / 列表缩进超过一层：整行按字面输出，不参与解析
          private def literal_line?(line : String) : Bool
            stripped = line.lstrip
            return true if stripped.starts_with?('|') || stripped.starts_with?('<')
            return true if stripped.starts_with?('>') # 引用块未覆盖，按字面
            false
          end

          # 列表缩进 → 嵌套深度（只支持一层；更深也压到 1，避免错位）
          private def depth_of(indent : String) : Int32
            return 0 if indent.empty?
            indent.size >= 2 ? 1 : 1
          end

          # 行内粗体 `**x**` / `__x__`、斜体 `*x*` / `_x_`；未闭合按字面。
          def parse_inline(text : String) : Array(Inline)
            graphemes = text.graphemes.map(&.to_s)
            inlines = Array(Inline).new
            buffer = String::Builder.new
            index = 0
            while index < graphemes.size
              current = graphemes[index]
              if current == "*" || current == "_"
                doubled = index + 1 < graphemes.size && graphemes[index + 1] == current
                marker = doubled ? current.to_s + current.to_s : current.to_s
                after = index + marker.size
                closing = nil
                # CommonMark 口径：开标记后不能紧跟空白（`2 * 3` 是乘法），
                # 闭标记前不能是空白（结尾的 `**` 就按字面留）
                if after < graphemes.size && !whitespace?(graphemes[after])
                  closing = find_closing(graphemes, after, marker)
                end
                if closing
                  buffer = flush_inline(inlines, buffer)
                  content = graphemes[(index + marker.size)...closing].join
                  inlines << Inline.new(content, doubled ? InlineKind::Bold : InlineKind::Italic) unless content.empty?
                  index = closing + marker.size
                  next
                end
              end
              buffer << current
              index += 1
            end
            flush_inline(inlines, buffer)
            inlines
          end

          # 从 from 起找 marker 的闭合位置（`**` 不会被单个 `*` 误匹配；
          # 闭合标记前一个字符不能是空白）
          private def find_closing(graphemes : Array(String), from : Int32, marker : String) : Int32?
            index = from
            size = marker.size
            while index + size <= graphemes.size
              matched = graphemes[index, size].join == marker
              return index if matched && !whitespace?(graphemes[index - 1])
              index += 1
            end
            nil
          end

          private def whitespace?(grapheme : String) : Bool
            grapheme == " " || grapheme == "\t" || grapheme == "\n"
          end

          private def flush_inline(inlines : Array(Inline), buffer : String::Builder) : String::Builder
            return buffer if buffer.bytesize.zero?
            inlines << Inline.new(buffer.to_s)
            String::Builder.new
          end

          # ── 渲染 ────────────────────────────────────────────────────────────

          # 把块列表排成逻辑行。`prefix` 只贴在首行（如 `[agent] `），续行按
          # `hanging` 列缩进——与旧 `wrapped_transcript` 的悬挂缩进口径一致。
          def render(blocks : Array(Block), width : Int32,
                     prefix : String = "", hanging : Int32 = 0) : Array(Backdrop::Line)
            return Array(Backdrop::Line).new if width <= 0
            lines = Array(Backdrop::Line).new
            blocks.each_with_index do |block, index|
              first_prefix = index.zero? ? prefix : ""
              lines.concat(render_block(block, width, first_prefix, hanging))
            end
            lines
          end

          private def render_block(block : Block, width : Int32,
                                   prefix : String, hanging : Int32) : Array(Backdrop::Line)
            case block.kind
            in Kind::CodeBlock then render_code(block, width, prefix)
            in Kind::Heading   then wrap_segments(heading_segments(block), width, prefix, hanging)
            in Kind::ListItem  then wrap_segments(list_segments(block), width, prefix, hanging)
            in Kind::Paragraph then wrap_segments(paragraph_segments(block), width, prefix, hanging)
            end
          end

          private def paragraph_segments(block : Block) : Array(Segment)
            inline_segments(block.inlines)
          end

          private def heading_segments(block : Block) : Array(Segment)
            tone = block.level <= 2 ? Backdrop::Tone::Accent : Backdrop::Tone::Muted
            segments = inline_segments(block.inlines, tone: tone, emphasis: Backdrop::Emphasis::Bold)
            segments
          end

          private def list_segments(block : Block) : Array(Segment)
            indent = block.depth.zero? ? "" : "  "
            marker = block.ordered? ? "#{indent}#{block.number}. " : "#{indent}- "
            segments = Array(Segment).new
            segments << Segment.new(marker, Backdrop::Tone::Muted)
            segments.concat(inline_segments(block.inlines))
            segments
          end

          private def inline_segments(inlines : Array(Inline),
                                      tone : Backdrop::Tone = Backdrop::Tone::Default,
                                      emphasis : Backdrop::Emphasis = Backdrop::Emphasis::None) : Array(Segment)
            inlines.map do |inline|
              case inline.kind
              in InlineKind::Plain  then Segment.new(inline.text, tone, emphasis)
              in InlineKind::Bold   then Segment.new(inline.text, tone, Backdrop::Emphasis::Bold)
              in InlineKind::Italic then Segment.new(inline.text, tone, Backdrop::Emphasis::Italic)
              end
            end
          end

          # 代码块：不折行，超宽横向截断并加省略号标记
          private def render_code(block : Block, width : Int32,
                                  prefix : String) : Array(Backdrop::Line)
            lines = Array(Backdrop::Line).new
            first = prefix.empty? ? "" : prefix
            if language = block.language
              lines << Backdrop::Line.tone(Text.truncate("#{first}  ```#{language}", width), Backdrop::Tone::Muted)
            end
            block.code_lines.each do |code|
              segments = Array(Segment).new
              segments << Segment.new("  │ ", Backdrop::Tone::Border)
              Highlight.tokens(code, block.language).each do |text, tone|
                segments << Segment.new(text, tone)
              end
              lines << truncate_segments(segments, width)
            end
            lines
          end

          # 单行（不折行）渲染：拼完后超宽截断
          private def truncate_segments(segments : Array(Segment), width : Int32) : Backdrop::Line
            cells = Array(Tuple(String, Backdrop::Tone, Backdrop::Emphasis)).new
            column = 0
            truncated = false
            segments.each do |segment|
              segment.text.each_grapheme do |grapheme|
                text = grapheme.to_s
                size = Text.width_of(text)
                next if size <= 0
                if column + size > width
                  truncated = true
                  break
                end
                cells << {text, segment.tone, segment.emphasis}
                (1...size).each { cells << {"", segment.tone, segment.emphasis} }
                column += size
              end
              break if truncated
            end
            if truncated
              # 给省略号腾出一列（宽字素时可能要多腾一列）
              while column + 1 > width && !cells.empty?
                last = cells.pop
                column -= Text.width_of(last[0])
              end
              cells << {Glyph::ELLIPSIS, Backdrop::Tone::Muted, Backdrop::Emphasis::None}
            end
            assemble(cells)
          end

          # 按宽度折行，续行用 hanging 列空格缩进
          private def wrap_segments(segments : Array(Segment), width : Int32,
                                    prefix : String, hanging : Int32) : Array(Backdrop::Line)
            indent = " " * hanging
            indent_width = hanging.clamp(0, width - 1)
            lines = Array(Backdrop::Line).new
            cells = Array(Tuple(String, Backdrop::Tone, Backdrop::Emphasis)).new
            column = 0
            unless prefix.empty?
              prefix.each_grapheme do |grapheme|
                text = grapheme.to_s
                size = Text.width_of(text)
                break if column + size > width
                cells << {text, Backdrop::Tone::Default, Backdrop::Emphasis::None}
                (1...size).each { cells << {"", Backdrop::Tone::Default, Backdrop::Emphasis::None} }
                column += size
              end
            end
            segments.each do |segment|
              segment.text.each_grapheme do |grapheme|
                text = grapheme.to_s
                size = Text.width_of(text)
                next if size <= 0
                if column + size > width && column > 0
                  lines << assemble(cells)
                  cells = indented(indent, indent_width)
                  column = indent_width
                end
                cells << {text, segment.tone, segment.emphasis}
                (1...size).each { cells << {"", segment.tone, segment.emphasis} }
                column += size
              end
            end
            lines << assemble(cells)
            lines
          end

          private def indented(indent : String,
                               width : Int32) : Array(Tuple(String, Backdrop::Tone, Backdrop::Emphasis))
            cells = Array(Tuple(String, Backdrop::Tone, Backdrop::Emphasis)).new
            used = 0
            indent.each_grapheme do |grapheme|
              size = Text.width_of(grapheme.to_s)
              break if used + size > width
              cells << {grapheme.to_s, Backdrop::Tone::Default, Backdrop::Emphasis::None}
              (1...size).each { cells << {"", Backdrop::Tone::Default, Backdrop::Emphasis::None} }
              used += size
            end
            cells
          end

          # 列单元 → 逻辑行：合并相同 (语义色, 字形) 的连续列
          private def assemble(cells : Array(Tuple(String, Backdrop::Tone, Backdrop::Emphasis))) : Backdrop::Line
            text = String::Builder.new
            spans = Array(Backdrop::Span).new
            start = 0
            current_tone = Backdrop::Tone::Default
            current_emphasis = Backdrop::Emphasis::None
            cells.each_with_index do |cell, index|
              tone = cell[1]
              emphasis = cell[2]
              if index.zero?
                current_tone = tone
                current_emphasis = emphasis
              elsif tone != current_tone || emphasis != current_emphasis
                spans << Backdrop::Span.new(start, index, current_tone, current_emphasis) unless plain?(current_tone, current_emphasis)
                start = index
                current_tone = tone
                current_emphasis = emphasis
              end
              text << cell[0]
            end
            unless cells.empty? || plain?(current_tone, current_emphasis)
              spans << Backdrop::Span.new(start, cells.size, current_tone, current_emphasis)
            end
            Backdrop::Line.new(text.to_s, spans)
          end

          private def plain?(tone : Backdrop::Tone, emphasis : Backdrop::Emphasis) : Bool
            tone.default? && emphasis.none?
          end
        end
      end
    end
  end
end
