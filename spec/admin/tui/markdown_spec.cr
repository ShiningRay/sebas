require "spec"
require "../../../src/admin/tui/widget/markdown"
require "../../../src/admin/tui/widget/highlight"
require "../../../src/admin/tui/widget/transcript"
require "../../../src/admin/tui/backdrop/screen"
require "../../../src/admin/tui/console_state"

# markdown 渲染（M7.8-WP3 #582）：解析与渲染分开断言，最后验一次 widget 集成。
module Sebas
  module Admin
    module TUI
      module Widget
        describe Markdown do
          describe "解析" do
            it "识别 1–6 级标题与超过 6 级不识别" do
              blocks = Markdown.parse("# 一级\n### 三级\n####### 七级")
              blocks.size.should eq(3)
              blocks[0].kind.should eq(Markdown::Kind::Heading)
              blocks[0].level.should eq(1)
              blocks[1].level.should eq(3)
              blocks[2].kind.should eq(Markdown::Kind::Paragraph)
              blocks[2].inlines.first.text.should eq("####### 七级")
            end

            it "解析粗体、斜体与两种标记混排" do
              inlines = Markdown.parse_inline("先 **粗** 再 *斜* 再 __粗2__ 再 _斜2_")
              kinds = inlines.map(&.kind)
              kinds.should contain(Markdown::InlineKind::Bold)
              kinds.should contain(Markdown::InlineKind::Italic)
              inlines.select(&.kind.bold?).map(&.text).should eq(["粗", "粗2"])
              inlines.select(&.kind.italic?).map(&.text).should eq(["斜", "斜2"])
            end

            it "未闭合的强调标记按字面保留" do
              inlines = Markdown.parse_inline("2 * 3 = 6，** 未闭合")
              kinds = inlines.map(&.kind)
              kinds.uniq.should eq([Markdown::InlineKind::Plain])
              inlines.first.text.should eq("2 * 3 = 6，** 未闭合")
            end

            it "解析无序列表与一层嵌套" do
              blocks = Markdown.parse("- 一\n  - 一点一\n* 二")
              kinds = blocks.map(&.kind)
              kinds.uniq.should eq([Markdown::Kind::ListItem])
              blocks[0].depth.should eq(0)
              blocks[1].depth.should eq(1)
              blocks[2].ordered?.should be_false
            end

            it "解析有序列表序号" do
              blocks = Markdown.parse("1. 甲\n2) 乙")
              blocks.map(&.number).should eq([1, 2])
              blocks.each(&.ordered?.should(be_true))
            end

            it "解析围栏代码块与语言标记，未闭合也收下内容" do
              blocks = Markdown.parse("```crystal\nputs 1\n```\n\n```py\nx = 1")
              blocks.size.should eq(2)
              blocks[0].kind.should eq(Markdown::Kind::CodeBlock)
              blocks[0].language.should eq("crystal")
              blocks[0].code_lines.should eq(["puts 1"])
              blocks[1].language.should eq("py")
              blocks[1].code_lines.should eq(["x = 1"])
            end

            it "表格 / HTML / 引用 / 任务列表按字面段落保留" do
              lines = ["| a | b |", "<div>x</div>", "> 引用", "- [ ] 待办"]
              blocks = Markdown.parse(lines.join('\n'))
              blocks.each(&.kind.should(eq(Markdown::Kind::Paragraph)))
              blocks.map(&.inlines.first.text).should eq(lines)
            end
          end

          describe "渲染" do
            it "标题去掉 # 标记并用强调字形输出" do
              lines = Markdown.render(Markdown.parse("## 二级标题"), 40)
              lines.size.should eq(1)
              lines[0].text.should eq("二级标题")
              lines[0].text.should_not contain("#")
              lines[0].emphasis_at(0).should eq(Backdrop::Emphasis::Bold)
              lines[0].tone_at(0).should eq(Backdrop::Tone::Accent)
            end

            it "粗体与斜体带对应字形，区间按显示列计" do
              lines = Markdown.render(Markdown.parse("a **粗体** b *斜体*"), 40)
              line = lines.first
              line.text.should eq("a 粗体 b 斜体")
              line.emphasis_at(2).should eq(Backdrop::Emphasis::Bold)
              line.emphasis_at(9).should eq(Backdrop::Emphasis::Italic)
              line.emphasis_at(0).should eq(Backdrop::Emphasis::None)
            end

            it "无序与有序列表带标记，嵌套缩进两列" do
              lines = Markdown.render(Markdown.parse("- 一\n  1. 嵌套"), 40)
              lines[0].text.should eq("- 一")
              lines[1].text.should eq("  1. 嵌套")
            end

            it "CJK / emoji / 组合符混排按字素簇折行且不超宽" do
              text = "标题里的中文和 👍 还有 e\u0301 组合符都要正确折行"
              lines = Markdown.render(Markdown.parse(text), 12)
              lines.each do |line|
                Text.display_width(line.text).should be <= 12
              end
              lines.map(&.text).join.should eq(text)
            end

            it "代码块不折行，超宽横向截断并加省略号" do
              code = "puts #{("abcdefghij" * 6)}"
              lines = Markdown.render(Markdown.parse("```crystal\n#{code}\n```"), 20)
              lines.size.should eq(2) # 语言标记行 + 一行代码
              lines[0].text.should contain("crystal")
              lines[1].text.ends_with?("…").should be_true
              Text.display_width(lines[1].text).should be <= 20
            end

            it "代码高亮覆盖关键字 / 字符串 / 注释 / 数字四类" do
              lines = Markdown.render(
                Markdown.parse("```crystal\ndef f(x) # 注释\n  return \"s\" + 42\n```"), 60)
              tone_of = ->(line : Backdrop::Line, needle : String) do
                column = line.text.index(needle) || raise "缺少片段：#{needle}"
                line.tone_at(column)
              end
              keyword = lines.find!(&.text.includes?("def"))
              comment = lines.find!(&.text.includes?("注释"))
              number = lines.find!(&.text.includes?("42"))
              string = lines.find!(&.text.includes?("\"s\""))
              tone_of.call(keyword, "def").should eq(Backdrop::Tone::Accent)
              tone_of.call(comment, "注释").should eq(Backdrop::Tone::Muted)
              tone_of.call(number, "42").should eq(Backdrop::Tone::Selected)
              tone_of.call(string, "\"s\"").should eq(Backdrop::Tone::Approval)
            end

            it "未覆盖语法按字面输出，不吞字" do
              lines = Markdown.render(Markdown.parse("| a | b |\n<div>x</div>"), 40)
              lines.map(&.text).should eq(["| a | b |", "<div>x</div>"])
            end
          end

          describe "Highlight" do
            it "未知语言只输出纯文本片段" do
              tokens = Highlight.tokens("plain text", nil)
              tokens.size.should eq(1)
              tokens.first[1].should eq(Backdrop::Tone::Default)
            end

            it "按语言族识别注释前缀" do
              sql = Highlight.tokens("SELECT 1 -- 注释", "sql")
              sql.last[1].should eq(Backdrop::Tone::Muted)
              python = Highlight.tokens("x = 1  # note", "python")
              python.last[1].should eq(Backdrop::Tone::Muted)
            end
          end

          describe "配色开关" do
            it "关色时 markdown 与高亮输出零 ANSI" do
              state = ConsoleState.new
              state.sessions = [SessionEntry.new(session_key: "agent:main:local:tui:operator",
                label: "operator", kind: "user", status: "active",
                last_active_at: "2026-12-07T00:00:00Z")]
              state.select("agent:main:local:tui:operator")
              state.load_history([
                TranscriptEntry.new(cursor: 1_i64, role: "agent",
                  content: "# 标题\n**粗体** 与 *斜体*\n```crystal\ndef f\n  return 42 # 注释\n```"),
              ])
              rows = Transcript.render(state, 60, 20)
              sink = IO::Memory.new
              screen = Backdrop::HeadlessScreen.new(IO::Memory.new, sink, width: 60, height: 20)
              screen.colorize(false)
              screen.draw(rows, nil)
              sink.to_s.scan(/\e\[[0-9;]*m/).empty?.should be_true
              plain = rows.map(&.text).join('\n')
              plain.should contain("标题")
              plain.should contain("粗体")
              plain.should contain("def")
            end
          end

          describe "Transcript 集成" do
            it "agent 回复走 markdown，user 回复保持字面" do
              state = ConsoleState.new
              state.sessions = [SessionEntry.new(session_key: "agent:main:local:tui:operator",
                label: "operator", kind: "user", status: "active",
                last_active_at: "2026-12-07T00:00:00Z")]
              state.select("agent:main:local:tui:operator")
              state.load_history([
                TranscriptEntry.new(cursor: 1_i64, role: "agent", content: "## 结论\n- 全部成功"),
                TranscriptEntry.new(cursor: 2_i64, role: "user", content: "**保持字面**"),
              ])
              lines = Transcript.wrapped_transcript(state, 60)
              texts = lines.map(&.text)
              texts.should contain("[agent] 结论")
              texts.any?(&.includes?("**保持字面**")).should be_true
              texts.any?(&.includes?("## 结论")).should be_false
            end
          end
        end
      end
    end
  end
end
