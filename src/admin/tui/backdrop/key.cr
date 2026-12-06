require "termisu"

# 键位语义层（M7.8-WP1 #580）：终端原始字节与语义键之间的唯一映射表。
#
# 旧 `keys.cr` 已被 termisu 取代（raw / alt-screen / resize / 输入解析），
# 但**键位语义**是本仓库自己的契约（`console_spec` 与 `app.cr` 按键位分支），
# 不能随底座替换而漂移。因此本文件保留同一组 `Key` 取值，并提供两条输入通道：
#
# - 真实 TTY：termisu 的 `Event::Key` 经 `KeyMap.from_termisu` 归一化；
# - 注入 IO（headless / 管道 / `sebas tui` 非 TTY 降级）：`KeyDecoder` 直接解字节。
#
# 第二条通道是必需的：termisu 的 `Input::Parser` 绑定 `Reader`（fd 级，
# Windows 走 `ReadConsoleInputExW`），在 `IO.pipe` / `IO::Memory` 上不可用。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 语义键：与旧 `Keys::Kind` 一一对应，顺序无关，取值集合不变。
        enum Key
          Char
          Enter
          Backspace
          Delete
          Left
          Right
          Up
          Down
          PageUp
          PageDown
          Home
          End
          Tab
          Escape
          CtrlC
          CtrlE
          CtrlA
          CtrlP
          Unknown
        end

        record KeyEvent, key : Key, char : Char?

        def self.char_event(char : Char) : KeyEvent
          KeyEvent.new(Key::Char, char)
        end

        def self.key_event(key : Key) : KeyEvent
          KeyEvent.new(key, nil)
        end

        # termisu 事件 → 语义键。只做映射，不做状态判断（状态在 `ConsoleState`）。
        module KeyMap
          extend self

          def from_termisu(event : Termisu::Event::Key) : KeyEvent
            key = event.key
            return ctrl_event(key) if event.ctrl?
            char = event.char
            return Backdrop.char_event(char) if char && !control_key?(key)
            plain_event(key, char)
          end

          # Ctrl 组合只认本仓库用到的四个；其余一律 Unknown，避免把
          # 「Ctrl+任意键」误当成普通字符塞进输入框。
          private def ctrl_event(key : Termisu::Input::Key) : KeyEvent
            case key
            when .lower_c?, .upper_c? then Backdrop.key_event(Key::CtrlC)
            when .lower_e?, .upper_e? then Backdrop.key_event(Key::CtrlE)
            when .lower_a?, .upper_a? then Backdrop.key_event(Key::CtrlA)
            when .lower_p?, .upper_p? then Backdrop.key_event(Key::CtrlP)
            else                           Backdrop.key_event(Key::Unknown)
            end
          end

          private def control_key?(key : Termisu::Input::Key) : Bool
            case key
            when .enter?, .tab?, .backspace?, .escape? then true
            else                                            false
            end
          end

          private def plain_event(key : Termisu::Input::Key, char : Char?) : KeyEvent
            special = special_key(key)
            return Backdrop.key_event(special) if special
            char ? Backdrop.char_event(char) : Backdrop.key_event(Key::Unknown)
          end

          # 导航/编辑类按键到语义键的固定映射（查表，避免高位分支）
          private SPECIAL_KEYS = {
            Termisu::Input::Key::Enter     => Key::Enter,
            Termisu::Input::Key::Tab       => Key::Tab,
            Termisu::Input::Key::Backspace => Key::Backspace,
            Termisu::Input::Key::Escape    => Key::Escape,
            Termisu::Input::Key::Delete    => Key::Delete,
            Termisu::Input::Key::Up        => Key::Up,
            Termisu::Input::Key::Down      => Key::Down,
            Termisu::Input::Key::Left      => Key::Left,
            Termisu::Input::Key::Right     => Key::Right,
            Termisu::Input::Key::Home      => Key::Home,
            Termisu::Input::Key::End       => Key::End,
            Termisu::Input::Key::PageUp    => Key::PageUp,
            Termisu::Input::Key::PageDown  => Key::PageDown,
          }

          private def special_key(key : Termisu::Input::Key) : Key?
            SPECIAL_KEYS[key]?
          end
        end

        # 注入 IO 的字节 → 语义键（旧 `Keys::Decoder` 的等价实现）。
        #
        # 增量解码：跨 read 边界的半个转义序列 / 半个 UTF-8 字符留待下次。
        # 语义与 termisu 通道保持一致，`server_key` 之类的终端差异不泄漏到上层。
        class KeyDecoder
          ESC = 0x1B_u8

          # 转义序列缓冲上限：真实序列最长 16 字节左右，超出说明是杂散字节，
          # 直接丢弃，避免缓冲区无限增长。
          MAX_SEQUENCE = 32

          @buffer = [] of UInt8

          def feed(bytes : Bytes) : Array(KeyEvent)
            bytes.each { |byte| @buffer << byte }
            drain
          end

          def feed(text : String) : Array(KeyEvent)
            feed(text.to_slice)
          end

          # 流结束：残留的 ESC 当独立 Escape（真实终端里单按 Esc 就是这种情况）
          def flush : Array(KeyEvent)
            events = drain
            unless @buffer.empty?
              events << Backdrop.key_event(Key::Escape)
              @buffer.clear
            end
            events
          end

          private def drain : Array(KeyEvent)
            events = Array(KeyEvent).new
            loop do
              event = next_event
              break if event.nil?
              events << event
            end
            events
          end

          private def next_event : KeyEvent?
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
            when 0x03_u8
              consume(Key::CtrlC)
            when 0x05_u8
              consume(Key::CtrlE)
            when 0x01_u8
              consume(Key::CtrlA)
            when 0x10_u8
              consume(Key::CtrlP)
            else
              utf8_event
            end
          end

          private def consume(key : Key) : KeyEvent
            @buffer.shift
            Backdrop.key_event(key)
          end

          # ESC 序列：`ESC [ <参数> <终结符>`（CSI）与 `ESC O <终结符>`（SS3）。
          # 终结符按语义映射，`~` 形式再看第一个数字参数（`1;5A` 这类修饰组合
          # 也走同一解析，不能无条件等 `~`，否则后续按键会被永久吞掉）。
          private def escape_event : KeyEvent?
            if @buffer.size == 1
              @buffer.shift
              return Backdrop.key_event(Key::Escape)
            end
            second = @buffer[1]
            unless second == 0x5B_u8 || second == 0x4F_u8 # '[' 或 'O'
              @buffer.shift
              return Backdrop.key_event(Key::Escape)
            end

            final_index = first_final_index
            if final_index.nil?
              if @buffer.size > MAX_SEQUENCE
                @buffer.clear
                return Backdrop.key_event(Key::Unknown)
              end
              return
            end

            final = @buffer[final_index]
            params = @buffer[2...final_index].map(&.unsafe_chr).join
            @buffer.shift(final_index + 1)
            Backdrop.key_event(sequence_key(params, final))
          end

          private def first_final_index : Int32?
            index = 2
            while index < @buffer.size
              byte = @buffer[index]
              return index if byte >= 0x40_u8 && byte <= 0x7E_u8
              index += 1
            end
            nil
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
          private def utf8_event : KeyEvent?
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
            char ? Backdrop.char_event(char) : Backdrop.key_event(Key::Unknown)
          rescue ::Exception
            @buffer.shift
            Backdrop.key_event(Key::Unknown)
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
