require "./key"

# 注入 IO 的字节 → 语义键（M7.8-WP4 #583 从 key.cr 拆出）。
#
# 只在 headless / 管道 / 非 TTY 降级路径使用：termisu 的 `Input::Parser` 绑定
# fd 级 `Reader`（Windows 走 `ReadConsoleInputExW`），`IO.pipe` 上不可用。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 旧 `Keys::Decoder` 的等价实现。
        #
        # 增量解码：跨 read 边界的半个转义序列 / 半个 UTF-8 字符留待下次。
        # 语义与 termisu 通道保持一致，`server_key` 之类的终端差异不泄漏到上层。
        class KeyDecoder
          ESC = 0x1B_u8

          # 转义序列缓冲上限：真实序列最长 16 字节左右，超出说明是杂散字节，
          # 直接丢弃，避免缓冲区无限增长。
          MAX_SEQUENCE = 32

          # 粘贴内容上限：正常粘贴远小于此值，超出说明输入流异常。
          MAX_PASTE_SIZE = 1 << 20

          @buffer = [] of UInt8

          # 粘贴态：看到 `ESC[200~` 之后，原样累积字节直到 `ESC[201~`。
          # 这段内容里的 ESC/回车/汉字都是数据，不能走常规解码（否则多行
          # 粘贴会被拆成逐行 Enter，转义序列还会被当成按键）。
          @pasting = false
          @paste_buffer = [] of UInt8

          PASTE_END = Bytes[0x1B_u8, 0x5B_u8, 0x32_u8, 0x30_u8, 0x31_u8, 0x7E_u8]

          def feed(bytes : Bytes) : Array(InputEvent)
            bytes.each { |byte| @buffer << byte }
            drain
          end

          def feed(text : String) : Array(InputEvent)
            feed(text.to_slice)
          end

          # 流结束：残留的 ESC 当独立 Escape（真实终端里单按 Esc 就是这种情况）
          def flush : Array(InputEvent)
            events = drain
            if @pasting && !@paste_buffer.empty?
              text = String.new(Bytes.new(@paste_buffer.size) { |index| @paste_buffer[index] })
              @paste_buffer.clear
              @pasting = false
              events << PasteEvent.new(text)
            end
            unless @buffer.empty?
              events << Backdrop.key_event(Key::Escape)
              @buffer.clear
            end
            events
          end

          private def drain : Array(InputEvent)
            events = Array(InputEvent).new
            loop do
              event = next_event
              break if event.nil?
              events << event
            end
            events
          end

          private def next_event : InputEvent?
            return paste_progress if @pasting
            return if @buffer.empty?
            case @buffer.first
            when ESC
              escape_event
            when 0x0D_u8, 0x0A_u8
              consume(Key::Enter)
            when 0x7F_u8, 0x08_u8
              consume(Key::Backspace)
            when 0x09_u8
              consume(Key::Tab)
            else
              control_event || utf8_event
            end
          end

          # 控制字节 → 语义键。与 `KeyMap.from_termisu` 的 Ctrl 分支一一对应：
          # 注入 IO 与真终端两条输入路径必须解出同一套键位，否则行为会分叉。
          CONTROL_KEYS = {
            0x03_u8 => Key::CtrlC,
            0x05_u8 => Key::CtrlE,
            0x01_u8 => Key::CtrlA,
            0x10_u8 => Key::CtrlP,
            0x14_u8 => Key::CtrlT,
            0x0E_u8 => Key::CtrlN,
            0x04_u8 => Key::CtrlD,
            0x12_u8 => Key::CtrlR,
            0x0C_u8 => Key::CtrlL,
            0x15_u8 => Key::CtrlU,
          }

          private def control_event : KeyEvent?
            key = CONTROL_KEYS[@buffer.first]?
            return if key.nil?
            consume(key)
          end

          private def consume(key : Key) : KeyEvent
            @buffer.shift
            Backdrop.key_event(key)
          end

          # ESC 序列：`ESC [ <参数> <终结符>`（CSI）、`ESC O <终结符>`（SS3）。
          #
          # 先把参数段与终结符精确切出来再查表；未登记的序列（kitty keyboard
          # protocol 的 `ESC [ 99;5u` 之类）整体消费并返回 `Unknown`，既不猜键位，
          # 也不会把后续按键当成参数吞掉。
          private def escape_event : InputEvent?
            if @buffer.size == 1
              @buffer.shift
              return Backdrop.key_event(Key::Escape)
            end
            second = @buffer[1]
            return meta_event(second) unless second == 0x5B_u8 || second == 0x4F_u8
            sequence_event
          end

          # `ESC <可打印字符>`：Alt+该字符（xterm 的 meta 前缀）。
          # 不是可打印字节时（例如 ESC ESC）按独立 Escape 处理。
          private def meta_event(second : UInt8) : InputEvent?
            @buffer.shift
            if second >= 0x20_u8 && second != 0x7F_u8
              return utf8_event(::Termisu::Input::Modifier::Alt)
            end
            Backdrop.key_event(Key::Escape)
          end

          # CSI/SS3：切出参数段与终结符后查表。未登记序列整体消费为 `Unknown`。
          private def sequence_event : InputEvent?
            start = 2 # 参数起点（`[` / `O` 之后）
            index = parameter_end(start)
            if index >= @buffer.size
              return pending_sequence
            end
            final = @buffer[index]
            params = @buffer[start...index].map(&.unsafe_chr).join
            @buffer.shift(index + 1)
            dispatch_sequence(params, final)
          end

          # 参数段：数字、`;`、`:`、`<`、`=`、`?`；终结符是其后第一个 0x40–0x7E
          private def parameter_end(start : Int32) : Int32
            index = start
            while index < @buffer.size
              byte = @buffer[index]
              break if byte >= 0x40_u8 && byte <= 0x7E_u8
              index += 1
            end
            index
          end

          # 参数段未结束：等更多输入；超过上限则丢弃并报 Unknown。
          private def pending_sequence : InputEvent?
            if @buffer.size > MAX_SEQUENCE
              @buffer.clear
              return Backdrop.key_event(Key::Unknown)
            end
            nil
          end

          private def dispatch_sequence(params : String, final : UInt8) : InputEvent?
            return begin_paste if final == 0x7E_u8 && params == "200"
            if (final == 0x4D_u8 || final == 0x6D_u8) && params.starts_with?('<')
              return mouse_event(params, final == 0x6D_u8)
            end
            Backdrop.key_event(sequence_key(params, final), modifier_of(params))
          end

          # xterm 修饰键：`ESC [ 1 ; <code> A`（code = 1 + shift + 2*alt + 4*ctrl）
          private def modifier_of(params : String) : ::Termisu::Input::Modifier
            fields = params.split(';')
            return ::Termisu::Input::Modifier::None if fields.size < 2
            code = fields[1].to_i?
            return ::Termisu::Input::Modifier::None if code.nil?
            ::Termisu::Input::Modifier.from_xterm_code(code)
          end

          # 进入粘贴态：此后所有字节原样进 `@paste_buffer`，直到结束标记。
          private def begin_paste : InputEvent?
            @pasting = true
            @paste_buffer.clear
            paste_progress
          end

          # 粘贴态推进：把缓冲区字节搬进粘贴缓冲并找结束标记。
          # 标记未到时返回 nil（继续等下一次 read）。
          private def paste_progress : InputEvent?
            until @buffer.empty?
              if paste_ends_here?
                PASTE_END.size.times { @buffer.shift }
                @pasting = false
                text = String.new(Bytes.new(@paste_buffer.size) { |index| @paste_buffer[index] })
                @paste_buffer.clear
                return PasteEvent.new(text)
              end
              @paste_buffer << @buffer.shift
            end
            if @paste_buffer.size > MAX_PASTE_SIZE
              text = String.new(Bytes.new(@paste_buffer.size) { |index| @paste_buffer[index] })
              @paste_buffer.clear
              @pasting = false
              return PasteEvent.new(text)
            end
            nil
          end

          private def paste_ends_here? : Bool
            return false if @buffer.size < PASTE_END.size
            PASTE_END.size.times do |offset|
              return false unless @buffer[offset] == PASTE_END[offset]
            end
            true
          end

          # SGR 鼠标：`<b;x;y`，b 低两位是键号，32 表示运动，64/65 表示滚轮。
          private def mouse_event(params : String, release : Bool) : InputEvent?
            fields = params.lchop('<').split(';')
            return Backdrop.key_event(Key::Unknown) if fields.size < 3
            code = fields[0].to_i?
            column = fields[1].to_i?
            row = fields[2].to_i?
            return Backdrop.key_event(Key::Unknown) if code.nil? || column.nil? || row.nil?
            MouseEvent.new(mouse_button(code, release), column - 1, row - 1, (code & 32) != 0)
          end

          private def mouse_button(code : Int32, release : Bool) : MouseButton
            return MouseButton::Release if release
            return MouseButton::WheelUp if code == 64
            return MouseButton::WheelDown if code == 65
            case code & 3
            when 0 then MouseButton::Left
            when 1 then MouseButton::Middle
            when 2 then MouseButton::Right
            else        MouseButton::None
            end
          end

          private def sequence_key(params : String, final : UInt8) : Key
            return numeric_sequence(params.split(';').first? || "") if final == 0x7E_u8 # '~'
            key_for(final)
          end

          private def key_for(third : UInt8) : Key
            case third
            when 0x41_u8 then Key::Up
            when 0x42_u8 then Key::Down
            when 0x43_u8 then Key::Right
            when 0x44_u8 then Key::Left
            when 0x48_u8 then Key::Home
            when 0x46_u8 then Key::End
            else              Key::Unknown
            end
          end

          private def numeric_sequence(code : String) : Key
            case code
            when "1", "7" then Key::Home
            when "3"      then Key::Delete
            when "4", "8" then Key::End
            when "5"      then Key::PageUp
            when "6"      then Key::PageDown
            else               Key::Unknown
            end
          end

          # 普通字符：按 UTF-8 首字节宽度取完整码点，字节不全时等待更多输入。
          private def utf8_event(modifiers : ::Termisu::Input::Modifier = ::Termisu::Input::Modifier::None) : InputEvent?
            size = utf8_size(@buffer.first)
            if size.zero?
              @buffer.shift
              return Backdrop.key_event(Key::Unknown)
            end
            return if @buffer.size < size
            slice = Bytes.new(size)
            size.times { |index| slice[index] = @buffer[index] }
            @buffer.shift(size)
            char = String.new(slice).each_char.first?
            char ? Backdrop.char_event(char, modifiers) : Backdrop.key_event(Key::Unknown, modifiers)
          rescue ::Exception
            @buffer.shift
            Backdrop.key_event(Key::Unknown, modifiers)
          end

          private def utf8_size(byte : UInt8) : Int32
            return 1 if byte < 0x80
            return 2 if byte >= 0xC0 && byte < 0xE0
            return 3 if byte >= 0xE0 && byte < 0xF0
            return 4 if byte >= 0xF0 && byte < 0xF8
            0
          end
        end
      end
    end
  end
end
