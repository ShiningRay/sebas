require "../backdrop/line"

# 规则法代码高亮（M7.8-WP3 #582）。
#
# 只认四类 token：关键字、字符串、注释、数字；其余原样输出。刻意不做通用
# tokenizer——markdown 渲染是显示层，错认的代价是颜色不对，而不是代码出错。
# 颜色复用语义色（Keyword→Accent、String→Approval、Comment→Muted、
# Number→Selected），首版不做主题系统（见卡片非目标）。
module Sebas
  module Admin
    module TUI
      module Widget
        module Highlight
          extend self

          COMMON_KEYWORDS = %w[
            if else elsif unless while until for in do end then
            return break next case when begin rescue ensure raise
            def class module struct enum record alias macro
            true false nil null none None True False
            and or not
          ]

          FAMILY_KEYWORDS = {
            "crystal" => %w[require include extend private protected abstract self super yield typeof as of is_a? with],
            "ruby"    => %w[require include extend private protected def self yield super lambda proc attr_accessor],
            "python"  => %w[import from as with try except finally pass global nonlocal lambda yield async await],
            "js"      => %w[function const let var new import export from default async await try catch finally throw typeof instanceof this undefined],
            "ts"      => %w[function const let var new import export from default async await try catch finally throw typeof interface type implements],
            "go"      => %w[func package import var const type interface chan map range go defer switch select],
            "rust"    => %w[fn let mut pub use mod impl trait match loop self Self Some Ok Err],
            "sh"      => %w[fi esac done function export local echo cd exit source],
            "sql"     => %w[SELECT FROM WHERE INSERT UPDATE DELETE JOIN ON GROUP BY ORDER LIMIT CREATE TABLE VALUES SET],
            "json"    => [] of String,
            "yaml"    => [] of String,
          }

          # 各语言族的注释前缀（顺序即优先级）
          COMMENT_PREFIXES = {
            "crystal" => ["#"],
            "ruby"    => ["#"],
            "python"  => ["#"],
            "sh"      => ["#"],
            "yaml"    => ["#"],
            "js"      => ["//"],
            "ts"      => ["//"],
            "go"      => ["//"],
            "rust"    => ["//"],
            "sql"     => ["--"],
            "json"    => [] of String,
          }

          # 把一行代码切成 (文本, 语义色) 片段；不加字形，交给渲染层决定
          def tokens(line : String, language : String?) : Array(Tuple(String, Backdrop::Tone))
            family = family_of(language)
            return [{line, Backdrop::Tone::Default}] if line.empty?
            keywords = keywords_for(family)
            comments = COMMENT_PREFIXES[family]? || ["#"]
            graphemes = line.graphemes.map(&.to_s)
            segments = Array(Tuple(String, Backdrop::Tone)).new
            buffer = String::Builder.new
            index = 0
            while index < graphemes.size
              if comment_at?(graphemes, index, comments)
                buffer = flush(segments, buffer)
                segments << {graphemes[index..].join, Backdrop::Tone::Muted}
                break
              end
              char = graphemes[index]
              if char == "\"" || char == "'"
                closing = closing_quote(graphemes, index, char)
                buffer = flush(segments, buffer)
                segments << {graphemes[index..closing].join, Backdrop::Tone::Approval}
                index = closing + 1
                next
              end
              if digit?(char)
                stop = number_end(graphemes, index)
                buffer = flush(segments, buffer)
                segments << {graphemes[index...stop].join, Backdrop::Tone::Selected}
                index = stop
                next
              end
              if identifier_start?(char)
                stop = identifier_end(graphemes, index)
                word = graphemes[index...stop].join
                if keywords.includes?(word)
                  buffer = flush(segments, buffer)
                  segments << {word, Backdrop::Tone::Accent}
                else
                  buffer << word
                end
                index = stop
                next
              end
              buffer << char
              index += 1
            end
            flush(segments, buffer)
            segments
          end

          private def family_of(language : String?) : String
            return "generic" if language.nil?
            key = language.downcase.strip
            return key if FAMILY_KEYWORDS.has_key?(key)
            case key
            when "rb"                   then "ruby"
            when "py", "python3"        then "python"
            when "javascript", "jsx"    then "js"
            when "typescript", "tsx"    then "ts"
            when "golang"               then "go"
            when "bash", "shell", "zsh" then "sh"
            when "yml"                  then "yaml"
            else                             "generic"
            end
          end

          private def keywords_for(family : String) : Array(String)
            extra = FAMILY_KEYWORDS[family]? || [] of String
            extra.empty? ? COMMON_KEYWORDS : COMMON_KEYWORDS + extra
          end

          private def comment_at?(graphemes : Array(String), index : Int32,
                                  prefixes : Array(String)) : Bool
            prefixes.any? do |prefix|
              next false if index + prefix.size > graphemes.size
              graphemes[index, prefix.size].join == prefix
            end
          end

          # 未闭合的引号按字面到行尾，不伪造闭合
          private def closing_quote(graphemes : Array(String), start : Int32, quote : String) : Int32
            index = start + 1
            while index < graphemes.size
              return index if graphemes[index] == quote
              index += 1
            end
            graphemes.size - 1
          end

          private def digit?(grapheme : String) : Bool
            return false unless grapheme.size == 1
            char = grapheme[0]
            char >= '0' && char <= '9'
          end

          private def number_end(graphemes : Array(String), start : Int32) : Int32
            index = start
            seen_dot = false
            while index < graphemes.size
              char = graphemes[index]
              if digit?(char)
                index += 1
                next
              end
              if char == "." && !seen_dot && index + 1 < graphemes.size && digit?(graphemes[index + 1])
                seen_dot = true
                index += 1
                next
              end
              break
            end
            index
          end

          private def identifier_start?(grapheme : String) : Bool
            return false unless grapheme.size == 1
            char = grapheme[0]
            char.letter? || char == '_' || char == '@' || char == '$'
          end

          private def identifier_end(graphemes : Array(String), start : Int32) : Int32
            index = start
            while index < graphemes.size
              char = graphemes[index]
              break unless char.size == 1
              current = char[0]
              break unless current.letter? || current.number? || current == '_' || current == '@' || current == '$'
              index += 1
            end
            index
          end

          private def flush(segments : Array(Tuple(String, Backdrop::Tone)),
                            buffer : String::Builder) : String::Builder
            return buffer if buffer.bytesize.zero?
            segments << {buffer.to_s, Backdrop::Tone::Default}
            String::Builder.new
          end
        end
      end
    end
  end
end
