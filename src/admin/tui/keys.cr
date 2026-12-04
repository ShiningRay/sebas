require "./console_state"

# 键位解码（M6.5-WP5 #268）：把终端的原始字节流切成键事件。
# 终端以 raw 模式送字节（无行缓冲），方向键/PgUp 等是 ANSI 转义序列，
# 需要在此聚合成语义键。纯函数 + 增量解码器（跨 read 边界的半个序列留待下次）。
module Sebas
  module Admin
    module TUI
      module Keys
        enum Kind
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

        record KeyEvent, kind : Kind, char : Char?

        def self.char(char : Char) : KeyEvent
          KeyEvent.new(Kind::Char, char)
        end

        def self.key(kind : Kind) : KeyEvent
          KeyEvent.new(kind, nil)
        end

        # 增量解码器：feed 增补字节，返回本次能完整判定的键；
        # 未完成的转义序列留在缓冲里等后续字节。
        class Decoder
          ESC = 0x1B_u8

          @buffer = [] of UInt8

          def feed(bytes : Bytes) : Array(KeyEvent)
            bytes.each { |byte| @buffer << byte }
            drain
          end

          def feed(text : String) : Array(KeyEvent)
            feed(text.to_slice)
          end

          # 流结束：把残留的 ESC 当独立 Escape 处理（真实终端里单按 Esc 会是这种情况）
          def flush : Array(KeyEvent)
            events = drain
            unless @buffer.empty?
              events << Keys.key(Kind::Escape)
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
            first = @buffer.first
            case first
            when ESC
              escape_event
            when 0x0D_u8, 0x0A_u8
              @buffer.shift
              Keys.key(Kind::Enter)
            when 0x7F_u8, 0x08_u8
              @buffer.shift
              Keys.key(Kind::Backspace)
            when 0x09_u8
              @buffer.shift
              Keys.key(Kind::Tab)
            when 0x03_u8
              @buffer.shift
              Keys.key(Kind::CtrlC)
            when 0x05_u8
              @buffer.shift
              Keys.key(Kind::CtrlE)
            when 0x01_u8
              @buffer.shift
              Keys.key(Kind::CtrlA)
            when 0x10_u8
              @buffer.shift
              Keys.key(Kind::CtrlP)
            else
              utf8_event
            end
          end

          # 转义序列缓冲上限：真实序列最长 16 字节左右，超出说明是杂散字节，
          # 直接丢弃避免缓冲区无限增长（曾因未消费字节导致 OOM）。
          MAX_SEQUENCE = 32

          # ESC 序列：
          # - `ESC [ <参数> <终结符>`（CSI）：终结符在 0x40..0x7E，参数可为空；
          # - `ESC O <终结符>`（SS3）：如 `O H`；
          # 终结符按语义映射，`~` 形式再看第一个数字参数（`1;5A` 这类修饰组合也走同一解析，
          # 不能无条件等 `~`，否则后续按键会被永久吞掉）。
          private def escape_event : KeyEvent?
            if @buffer.size == 1
              @buffer.shift
              return Keys.key(Kind::Escape)
            end
            second = @buffer[1]
            # Alt+键 等其它组合：吞掉 ESC 后按普通字符处理
            unless second == 0x5B_u8 || second == 0x4F_u8 # '[' 或 'O'
              @buffer.shift
              return Keys.key(Kind::Escape)
            end

            final_index = first_final_index
            if final_index.nil?
              # 序列未完成：等更多字节；但缓冲超限说明永远等不到终结符
              if @buffer.size > MAX_SEQUENCE
                @buffer.clear
                return Keys.key(Kind::Unknown)
              end
              return
            end

            final = @buffer[final_index]
            params = @buffer[2...final_index].map(&.unsafe_chr).join
            @buffer.shift(final_index + 1)
            Keys.key(sequence_key(params, final))
          end

          # 从下标 2 起找 CSI 终结符（0x40..0x7E）；没有则返回 nil
          private def first_final_index : Int32?
            index = 2
            while index < @buffer.size
              byte = @buffer[index]
              return index if byte >= 0x40_u8 && byte <= 0x7E_u8
              index += 1
            end
            nil
          end

          # 终结符 + 第一个数字参数 → 语义键
          private def sequence_key(params : String, final : UInt8) : Kind
            if final == 0x7E_u8 # '~'
              return numeric_sequence(params.split(';').first? || "")
            end
            key_for(final)
          end

          private def key_for(third : UInt8) : Kind
            case third
            when 0x41_u8 then Kind::Up
            when 0x42_u8 then Kind::Down
            when 0x43_u8 then Kind::Right
            when 0x44_u8 then Kind::Left
            when 0x48_u8 then Kind::Home
            when 0x46_u8 then Kind::End
            else              Kind::Unknown
            end
          end

          private def numeric_sequence(code : String) : Kind
            case code
            when "1", "7" then Kind::Home
            when "3"      then Kind::Delete
            when "4", "8" then Kind::End
            when "5"      then Kind::PageUp
            when "6"      then Kind::PageDown
            else               Kind::Unknown
            end
          end

          # 普通字符：按 UTF-8 首字节宽度取完整码点，字节不全时等待更多输入。
          private def utf8_event : KeyEvent?
            size = utf8_size(@buffer.first)
            if size.zero?
              # 非法首字节（如孤立的续字节）：吞掉，避免 drain 空转
              @buffer.shift
              return Keys.key(Kind::Unknown)
            end
            return if @buffer.size < size
            slice = Bytes.new(size)
            size.times { |index| slice[index] = @buffer[index] }
            @buffer.shift(size)
            Keys.char(String.new(slice).each_char.first)
          rescue ::Exception
            @buffer.shift
            Keys.key(Kind::Unknown)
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
