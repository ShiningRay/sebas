# Windows 控制台秘密输入（M4x-Setup-WP2，#558）。
#
# 只做「关回声」这一件事：`ENABLE_ECHO_INPUT` 清位，读完恢复原模式。
# 保留 `ENABLE_LINE_INPUT` 与 `ENABLE_PROCESSED_INPUT`，所以行编辑与
# Ctrl-C 取消仍是用户熟悉的语义（#558 验收要求 Ctrl-C / EOF 取消）。
# 非控制台句柄（管道、重定向）拿不到模式时按普通读取处理。
#
# 本文件只由 `hidden_input.cr` 在 `flag?(:windows)` 为真时 require，
# 因此这里不再重复包一层宏分支（外层再包会与 `lib` 声明一起触发宏展开问题）。
module Sebas
  module Platform
    module Setup
      module HiddenInput
        extend self

        ENABLE_ECHO_INPUT = 0x0004_u32
        # GetStdHandle 已由 Crystal stdlib 在 lib_c 里声明（processenv.cr），
        # 这里只补两个 console 模式函数，重复声明会触发 fun redefinition。
        STD_INPUT_HANDLE = 0xFFFFFFF6_u32 # -10 的无符号形态

        lib Console32
          fun get_console_mode = GetConsoleMode(handle : Void*, mode : UInt32*) : Int32
          fun set_console_mode = SetConsoleMode(handle : Void*, mode : UInt32) : Int32
        end

        def read_windows(input : IO) : String?
          handle = LibC.GetStdHandle(STD_INPUT_HANDLE)
          mode = 0_u32
          if handle.null? || Console32.get_console_mode(handle, pointerof(mode)) == 0
            return input.gets(chomp: true)
          end

          muted = mode & ~ENABLE_ECHO_INPUT
          changed = Console32.set_console_mode(handle, muted) != 0
          begin
            input.gets(chomp: true)
          ensure
            Console32.set_console_mode(handle, mode) if changed
          end
        end
      end
    end
  end
end
