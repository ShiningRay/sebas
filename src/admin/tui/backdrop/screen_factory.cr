require "./screen"
require "./terminal_screen"

# 屏幕后端工厂（M7.8-WP1 #580）。
#
# 单独成文件的原因：`terminal_screen.cr` 一被加载就会展开 termisu 的真实终端
# 路径（`Termisu.new` → `Terminfo.new` → 读取 TTY）。spec 与无 TTY 运行不需要
# 那条路径，`Screen.open` 里按需构造即可。
module Sebas
  module Admin
    module TUI
      module Backdrop
        # 真实终端判定：stdin/stdout 都是 TTY、TERM 有值且不是 dumb。
        # 任一不满足就走无头后端——这正是 R1：`Terminfo.new` 在 POSIX 上
        # TERM 未设会抛 `Termisu::Error`，判断必须发生在构造 termisu 之前。
        def self.terminal_available?(stdin : IO, stdout : IO) : Bool
          return false unless tty?(stdin) && tty?(stdout)
          term = ENV["TERM"]?
          return false if term.nil? || term.empty?
          term != "dumb"
        end

        private def self.tty?(io : IO) : Bool
          io.is_a?(IO::FileDescriptor) && io.tty?
        rescue ::Exception
          false
        end

        # 打开屏幕后端；`width`/`height` 给定即固定视口（spec 与 `--width`）。
        def self.open_screen(stdin : IO, stdout : IO,
                             width : Int32? = nil, height : Int32? = nil) : Screen
          if terminal_available?(stdin, stdout)
            begin
              return TerminalScreen.new(width: width, height: height)
            rescue ::Exception
              # 接管真实终端失败不阻塞会话：降级为无头渲染，界面照常可用
              Log.warn { "termisu 接管终端失败，降级为无头渲染" }
            end
          end
          HeadlessScreen.new(stdin, stdout, width: width, height: height)
        end
      end
    end
  end
end
