require "io/file_descriptor"

{% if flag?(:windows) %}
  require "./hidden_input_windows"
{% end %}

# 秘密输入的跨平台底座（M4x-Setup-WP2，#558）。
#
# 平台差异只有一件事需要特判：**关闭终端回声**。为此收敛成 `HiddenInput.read`，
# 问答逻辑（`Ui` / `Wizard`）不出现任何平台分支——proposal §2 要求
# 「跨平台行式 UI，不在业务层散落平台分支」。
#
# 非终端输入（管道、spec 的 StringIO）本来就没有回声可关，直接读一行即可；
# 绝不因为拿不到 termios 就拒绝输入，否则非 TTY 场景会凭空多一条失败路径。
module Sebas
  module Platform
    module Setup
      module HiddenInput
        extend self

        def read(input : IO) : String?
          {% if flag?(:windows) %}
            read_windows(input)
          {% else %}
            read_posix(input)
          {% end %}
        end

        {% unless flag?(:windows) %}
          # termios 只在拿得到 fd 时才有意义；拿不到就退化成普通读取。
          private def read_posix(input : IO) : String?
            fd = case input
                 when ::IO::FileDescriptor then input.fd
                 else
                   return input.gets(chomp: true)
                 end

            saved = uninitialized LibC::Termios
            return input.gets(chomp: true) unless LibC.tcgetattr(fd, pointerof(saved)) == 0

            masked = saved
            masked.c_lflag &= ~LibC::ECHO
            LibC.tcsetattr(fd, LibC::TCSANOW, pointerof(masked))
            begin
              input.gets(chomp: true)
            ensure
              LibC.tcsetattr(fd, LibC::TCSANOW, pointerof(saved))
            end
          end
        {% end %}
      end
    end
  end
end
