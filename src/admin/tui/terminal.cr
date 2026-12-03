require "./console_state"

# 终端支持层（M6.5-WP5 #268）：尺寸探测、raw 模式开关、ANSI 清屏。
# 自写路线（提案 §6.2）：不引入外部依赖；POSIX 走 `stty raw -echo`，
# Windows 在 terminal_windows.cr 用 SetConsoleMode。
# 非 TTY（spec 的 IO::Memory、管道重定向）不做 raw 切换，只输出 ANSI。
module Sebas
  module Admin
    module TUI
      module Terminal
        extend self

        DEFAULT_WIDTH  = 100
        DEFAULT_HEIGHT =  30

        record Size, width : Int32, height : Int32

        # 尺寸优先级：显式参数 > 环境变量 > 默认值（spec 通过参数固定，避免机器差异）。
        def size(stdout : IO) : Size
          width = env_int("COLUMNS") || tty_width(stdout) || DEFAULT_WIDTH
          height = env_int("LINES") || tty_height(stdout) || DEFAULT_HEIGHT
          Size.new(width.clamp(40, 400), height.clamp(8, 200))
        end

        private def env_int(name : String) : Int32?
          ENV[name]?.try(&.to_i?)
        end

        # 进入 raw 模式；返回是否真的切换了（非 TTY / 失败时 false，调用方照常渲染）。
        def enter_raw(stdin : IO, stdout : IO) : Bool
          return false unless interactive?(stdin, stdout)
          raw_enter
        rescue ::Exception
          false
        end

        def leave_raw(entered : Bool) : Nil
          return unless entered
          raw_leave
        rescue ::Exception
          nil
        end

        def interactive?(stdin : IO, stdout : IO) : Bool
          stdin_tty?(stdin) && stdout_tty?(stdout)
        end

        private def stdin_tty?(io : IO) : Bool
          io.is_a?(IO::FileDescriptor) && io.tty?
        rescue ::Exception
          false
        end

        private def stdout_tty?(io : IO) : Bool
          io.is_a?(IO::FileDescriptor) && io.tty?
        rescue ::Exception
          false
        end

        private def tty_width(io : IO) : Int32?
          io.is_a?(IO::FileDescriptor) ? io.winsize[1] : nil
        rescue ::Exception
          nil
        end

        private def tty_height(io : IO) : Int32?
          io.is_a?(IO::FileDescriptor) ? io.winsize[0] : nil
        rescue ::Exception
          nil
        end

        {% if flag?(:windows) %}
          # 实现在 terminal_windows.cr（仓库约定：Windows-only FFI 独立文件）
        {% else %}
          private def raw_enter : Bool
            status = Process.run("stty", ["raw", "-echo"], input: Process::Redirect::Inherit,
              output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
            status.success?
          end

          private def raw_leave : Nil
            Process.run("stty", ["sane"], input: Process::Redirect::Inherit,
              output: Process::Redirect::Inherit, error: Process::Redirect::Inherit)
          end
        {% end %}
      end
    end
  end
end

require "./terminal_windows"
