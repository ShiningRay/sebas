require "xml"
require "json"

module Sebas
  module Tools
    module Web
      # 正文提取（M7.6-WP2 #482；契约 web-search-fetch.md §9.2）。
      #
      # 确定性启发式，不声称等价 Mozilla Readability：同一份 HTML 永远得到
      # 同一份文本，提取器版本进缓存键。空提取返回空串，由上层映射成
      # `empty_extraction`——本类**绝不**回退成原始 HTML，否则脚本与导航会
      # 原样进 system prompt。
      module Extractor
        extend self

        VERSION = "heuristic-html-v1"

        ROOT_SELECTORS = ["//article", "//main", "//*[@role='main']", "//body"]

        SKIP_TAGS = %w[script style noscript nav footer aside form svg iframe template canvas select button]

        # 块级标签决定「换行」边界；行内标签（b/i/em/strong/a/code/span…）
        # 只影响文本拼接，不产生多余空行。
        BLOCK_TAGS = %w[p div section article main header footer h1 h2 h3 h4 h5 h6
          ul ol li blockquote pre table thead tbody tr td th dl dt dd figure figcaption hr br]

        # 段间空行只给这些标签，避免列表项之间被撑成两倍行距。
        SPACED_TAGS = %w[p blockquote h1 h2 h3 h4 h5 h6]

        # 短于这个长度的正文被视为「疑似需要 JS 渲染」的下限；只在原始 HTML
        # 明显更长时才提示，避免把小页面误判成空壳。
        JS_SUSPECT_HTML_BYTES = 500
        JS_SUSPECT_TEXT_CHARS = 120

        record Result, text : String, title : String?, js_suspected : Bool do
          def empty? : Bool
            text.empty?
          end
        end

        # 提取 HTML 正文。解析失败（畸形 HTML）由 libxml2 的容错恢复处理；
        # 连根节点都没有时返回空结果而不是抛异常——调用方按 empty_extraction
        # 处理，与「提取为空」同一条路径。
        def extract_html(html : String) : Result
          # 空文档直接算「提取为空」：让 fetcher 走 `empty_extraction`，
          # 而不是让 libxml2 抛 `Document is empty`。
          return Result.new("", nil, false) if html.strip.empty?

          document = ::XML.parse_html(html)
          root = ROOT_SELECTORS.compact_map { |selector| document.xpath_node(selector) }.first?
          return Result.new("", title_of(document), false) if root.nil?

          sink = Sink.new
          walk(root, sink)
          text = normalize_text(sink.render)
          title = title_of(document)
          suspected = text.size < JS_SUSPECT_TEXT_CHARS && html.bytesize > JS_SUSPECT_HTML_BYTES
          Result.new(text, title, suspected)
        end

        # 纯文本规范化：统一换行、去行尾空白、压掉三连空行。与 HTML 提取
        # 共用，保证两种来源的空白口径一致。
        def normalize_text(raw : String) : String
          text = raw.gsub("\r\n", "\n").gsub('\r', '\n')
          lines = text.split('\n').map(&.rstrip)
          collapsed = [] of String
          lines.each do |line|
            next if line.empty? && collapsed.last? == ""
            collapsed << line
          end
          collapsed.join("\n").strip
        end

        # JSON 做受限美化：解析失败不抛，退回原文（仍走同一套截断）。
        def normalize_json(raw : String) : String
          ::JSON.parse(raw).to_pretty_json
        rescue ::JSON::ParseException
          normalize_text(raw)
        end

        private def title_of(document : ::XML::Node) : String?
          %w[//title //h1].each do |selector|
            node = document.xpath_node(selector)
            next if node.nil?

            text = clean_inline(node.text)
            return text unless text.empty?
          end
          nil
        end

        private def walk(node : ::XML::Node, sink : Sink, in_pre : Bool = false) : Nil
          return emit_text(node, sink, in_pre) if node.text?
          return unless node.element?

          name = node.name.downcase
          return if hidden?(node)
          return if SKIP_TAGS.includes?(name)

          return emit_code(node, sink) if name == "pre"
          return sink.flush if name == "br"

          block = BLOCK_TAGS.includes?(name)
          sink.space if block && SPACED_TAGS.includes?(name)
          node.children.each { |child| walk(child, sink, in_pre || name == "code") }
          sink.flush if block
        end

        private def emit_text(node : ::XML::Node, sink : Sink, in_pre : Bool) : Nil
          text = in_pre ? node.content : clean_inline(node.content)
          sink.add(text) unless text.empty?
        end

        # 代码块整段保留内部空白，前后各断一次行。
        private def emit_code(node : ::XML::Node, sink : Sink) : Nil
          sink.flush
          sink.code(node.text)
          sink.flush
        end

        # 隐藏节点判定：`hidden`、`aria-hidden="true"` 与内联 style 的两种
        # 常见写法。属性存在值可能为空串，故用 `[]?` 而不是 `[]`。
        private def hidden?(node : ::XML::Node) : Bool
          return true unless node["hidden"]?.nil?
          return true if node["aria-hidden"]?.try(&.strip.downcase) == "true"

          style = node["style"]?.try(&.delete(' ').downcase)
          return false if style.nil?

          style.includes?("display:none") || style.includes?("visibility:hidden")
        end

        private def clean_inline(raw : String) : String
          raw.gsub(/[ \t\r\n]+/, " ").strip
        end

        # 行缓冲：把行内片段拼成一行，块级边界处落行。
        private class Sink
          @lines = [] of String
          @current = ""

          def add(text : String) : Nil
            @current = @current.empty? ? text : "#{@current} #{text}"
          end

          def flush : Nil
            line = @current.strip
            @current = ""
            @lines << line unless line.empty?
          end

          # 段前空行：连续多次调用只留一个。
          def space : Nil
            flush
            @lines << "" unless @lines.empty? || @lines.last == ""
          end

          def code(text : String) : Nil
            return if text.strip.empty?

            text.split('\n').each { |line| @lines << line.rstrip }
          end

          def render : String
            flush
            @lines.join("\n")
          end
        end
      end
    end
  end
end
