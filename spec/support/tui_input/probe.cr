require "../../../src/admin/tui/backdrop/key_decoder"

# 输入层探针（M7.8-WP4 #583）：从 stdin 读字节、用 `KeyDecoder` 解码，
# 每个事件打印一行，供 `tools/tui_input_e2e.cr` 在伪终端里断言。
#
# 单独编译运行（不进 spec 矩阵）：
#   crystal build spec/support/tui_input/probe.cr -o bin/tui_input_probe
#   printf '\e[200~a\nb\e[201~' | ./bin/tui_input_probe
module Sebas
  module Admin
    module TUI
      module InputProbe
        extend self

        def run(stdin : IO = STDIN, stdout : IO = STDOUT) : Nil
          decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
          buffer = Bytes.new(256)
          loop do
            count = stdin.read(buffer)
            if count.zero?
              decoder.flush.each { |event| stdout.puts describe(event) }
              break
            end
            decoder.feed(buffer[0, count]).each do |event|
              stdout.puts describe(event)
              stdout.flush
            end
          end
        end

        # 一行一个事件：`paste:<len>:<first line>` / `mouse:<button>:<col>:<row>` / `key:<name>`
        def describe(event : ::Sebas::Admin::TUI::Backdrop::InputEvent) : String
          case event
          when ::Sebas::Admin::TUI::Backdrop::PasteEvent
            head = event.text.lines.first? || ""
            "paste:#{event.text.size}:#{head}"
          when ::Sebas::Admin::TUI::Backdrop::MouseEvent
            "mouse:#{event.button}:#{event.column}:#{event.row}"
          else
            key = event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent)
            flags = [] of String
            flags << "ctrl" if key.modifiers.ctrl?
            flags << "alt" if key.modifiers.alt?
            flags << "shift" if key.modifiers.shift?
            suffix = flags.empty? ? "" : ":#{flags.join('+')}"
            "key:#{key.key}#{suffix}"
          end
        end
      end
    end
  end
end

::Sebas::Admin::TUI::InputProbe.run
