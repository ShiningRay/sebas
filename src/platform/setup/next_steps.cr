# 提交成功后的下一步提示（M4x-Setup-WP3，#559）。
#
# 契约 interactive-setup.md §10：引导只负责把配置写到磁盘，**不自动起常驻服务、
# 不打开公网端口、不安装系统服务**。所以这里只打印用户要自己执行的命令，且顺序
# 与"先 gateway 再 TUI"的既有约束一致（`sebas tui` 需要 gateway 的 discovery 文件）。
#
# 文案里的"未实测"是硬要求：setup 只校验了配置与凭据形状，没有调用真实 provider。
require "./answers"

module Sebas
  module Platform
    module Setup
      module NextSteps
        # `ready` 为 false（有残留项/回滚）时不提示下一步，避免把不完整配置当成可用配置。
        # `gateway_continues: true` 用于 `sebas gateway` 首次启动：本次命令会接着
        # 启动 gateway，所以不再提示用户重复执行启动命令；TUI 等其余下一步保留。
        def self.lines(answers : Answers, config_path : Path, ready : Bool,
                       gateway_continues : Bool = false) : Array(String)
          lines = [] of String
          return lines unless ready

          unless gateway_continues
            lines << "启动常驻 gateway：sebas gateway --config #{config_path}"
          end
          if answers.tui?
            lines << "另开一个终端进入 TUI：sebas tui"
          else
            lines << "按所选渠道接入后由 gateway 转发消息；本机 TUI 未启用"
          end
          lines << "gateway 启动后用 `sebas --help` 查看其余子命令。"
          lines << "提示：setup 未调用真实 provider（未实测）；首次对话前请确认凭据可用。"
          lines
        end
      end
    end
  end
end
