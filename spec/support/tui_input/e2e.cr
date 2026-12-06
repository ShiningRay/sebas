{% if flag?(:win32) %}
  # 本脚本依赖 POSIX 伪终端（`openpty`），Windows 上不适用：真实终端路径由
  # `spec/admin/tui/input_spec.cr` 覆盖字节解码与命中，终端差异不在三平台矩阵里追。
  STDERR.puts "tui_input_e2e 需要 POSIX 伪终端（Linux/macOS），Windows 跳过"
  exit 2
{% else %}
  require "termisu/testing"
  require "../../../src/admin/tui/backdrop/key_decoder"

  # 输入层端到端（M7.8-WP4 #583）：用真实伪终端把字节喂给 `bin/tui_input_probe`，
  # 再把子进程输出渲染进虚拟屏幕后断言。
  #
  # 刻意不进 `crystal spec` 矩阵：PTY 只在 Linux/macOS 可用，Windows 走
  # `input_spec.cr` 的字节级用例。
  #
  #   crystal build spec/support/tui_input/probe.cr -o bin/tui_input_probe
  #   crystal run spec/support/tui_input/e2e.cr
  module Sebas
    module Admin
      module TUI
        module InputE2E
          extend self

          PROBE = "bin/tui_input_probe"

          CASES = [
            {"括号粘贴多行", "\e[200~第一行\n第二行\e[201~", ["paste:7:第一行"]},
            {"粘贴后紧跟回车", "\e[200~a\nb\e[201~\r", ["paste:3:a", "key:Enter"]},
            {"左键点击", "\e[<0;5;3M", ["mouse:Left:4:2"]},
            {"滚轮下滚", "\e[<65;10;4M", ["mouse:WheelDown:9:3"]},
            {"Ctrl+方向上", "\e[1;5A", ["key:Up:ctrl"]},
            {"Alt+字符", "\ea", ["key:Char:alt"]},
            {"kitty 序列不误判", "\e[99;5u\r", ["key:Unknown", "key:Enter"]},
          ]

          def run : Int32
            failures = 0
            CASES.each do |(name, input, expected)|
              lines = capture(input)
              if expected.all? { |each| lines.includes?(each) }
                puts "PASS #{name} → #{lines.join(" | ")}"
              else
                failures += 1
                puts "FAIL #{name} 期望 #{expected.join(" | ")}，实得 #{lines.join(" | ")}"
              end
            end
            puts(failures.zero? ? "全部通过（#{CASES.size} 例）" : "失败 #{failures} 例")
            failures.zero? ? 0 : 1
          end

          # 起一次探针子进程，写入 input 后收集解码结果行
          private def capture(input : String) : Array(String)
            lines = [] of String
            ::Termisu::Testing.terminal(PROBE, cols: 100, rows: 30) do |term|
              term.wait_stable
              term.write(input)
              term.wait_stable
              lines = term.snapshot.split('\n').map(&.strip).reject(&.empty?)
              # 屏幕底部是 shell 提示残留，只留探针自己打印的行
              lines = lines.select(&.matches?(/\A(paste|mouse|key):/))
            end
            lines
          end
        end
      end
    end
  end

  exit ::Sebas::Admin::TUI::InputE2E.run
{% end %}
