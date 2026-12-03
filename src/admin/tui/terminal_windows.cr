# Windows-only FFI（M6.5-WP5 #268）：终端 raw 模式。
# 仓库约定：Windows-only FFI 独立文件，按 Win32 ABI 书写，CI 只保证编译；
# 真实控制台行为属 Windows 实测项（在本卡 PR 的「未实测」小节登记）。
#
# 目标：关掉行缓冲（ENABLE_LINE_INPUT）与回显（ENABLE_ECHO_INPUT），
# 打开虚拟终端序列（ENABLE_VIRTUAL_TERMINAL_PROCESSING / _INPUT），
# 退出时按进入前的原始 mode 还原，避免把用户终端留在 raw 状态。
#
# 绑定全部复用 Crystal 自带 LibC（`lib_c/x86_64-windows-msvc/c/consoleapi.cr`
# 已声明 GetConsoleMode / SetConsoleMode；`processenv.cr` 有 GetStdHandle；
# `winbase.cr` 有 STD_INPUT_HANDLE / STD_OUTPUT_HANDLE），不重复声明。
{% if flag?(:windows) %}
  module Sebas
    module Admin
      module TUI
        module Terminal
          ENABLE_PROCESSED_INPUT             = 0x0001_u32
          ENABLE_LINE_INPUT                  = 0x0002_u32
          ENABLE_ECHO_INPUT                  = 0x0004_u32
          ENABLE_VIRTUAL_TERMINAL_INPUT      = 0x0200_u32
          ENABLE_VIRTUAL_TERMINAL_PROCESSING = 0x0004_u32
          ENABLE_EXTENDED_FLAGS              = 0x0080_u32

          @@saved_input_mode : UInt32? = nil
          @@saved_output_mode : UInt32? = nil

          private def raw_enter : Bool
            input = ::LibC.GetStdHandle(::LibC::STD_INPUT_HANDLE)
            output = ::LibC.GetStdHandle(::LibC::STD_OUTPUT_HANDLE)
            return false if input.null? || output.null?
            input_mode = 0_u32
            output_mode = 0_u32
            return false if ::LibC.GetConsoleMode(input, pointerof(input_mode)) == 0
            return false if ::LibC.GetConsoleMode(output, pointerof(output_mode)) == 0
            @@saved_input_mode = input_mode
            @@saved_output_mode = output_mode
            new_input = (input_mode & ~ENABLE_LINE_INPUT & ~ENABLE_ECHO_INPUT & ~ENABLE_PROCESSED_INPUT) |
                        ENABLE_VIRTUAL_TERMINAL_INPUT | ENABLE_EXTENDED_FLAGS
            ::LibC.SetConsoleMode(input, new_input)
            ::LibC.SetConsoleMode(output, output_mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING)
            true
          end

          private def raw_leave : Nil
            if mode = @@saved_input_mode
              ::LibC.SetConsoleMode(::LibC.GetStdHandle(::LibC::STD_INPUT_HANDLE), mode)
            end
            if mode = @@saved_output_mode
              ::LibC.SetConsoleMode(::LibC.GetStdHandle(::LibC::STD_OUTPUT_HANDLE), mode)
            end
            @@saved_input_mode = nil
            @@saved_output_mode = nil
          end
        end
      end
    end
  end
{% end %}
