require "../../log"
require "../config/paths"
require "./setup_command"

# 首次启动：解析出的配置文件不存在时，不把「没配置」当拒启错误，而是进入
# 与 `sebas setup` 同一套向导与提交事务（interactive-setup.md §2/§5）。
#
# - 只在交互式入口（gateway / tui）调用；accounts 等管理命令保持 fail-closed。
# - 无 TTY 时由 SetupCommand 自己拒绝：不猜默认值、不写半份配置。
# - setup 的「不自动启动常驻服务」契约不变：gateway 调用方在 setup 成功后继续
#   原来的启动；tui 打印下一步后退出。
module Sebas
  module Platform
    module CLI
      module FirstRunSetup
        extend self
        Log = ::Sebas::Log.for("cli.first_run")

        # :nodoc:
        # 测试注入点：默认把路径上下文转给真实 `sebas setup`。spec 在不带 TTY
        # 的环境里替换它，才能覆盖 setup 成功后的分支。
        class_property runner : Proc(Config::PathContext, IO, IO, Bool, String?, Bool, Int32) = ->(ctx : Config::PathContext, stdin : IO, stdout : IO, gateway_continues : Bool, env_file : String?, no_env_file : Bool) do
          args = ["--config", ctx.config_path.to_s, "--data-dir", ctx.data_dir.to_s]
          args << "--env-file" << env_file if env_file
          args << "--no-env-file" if no_env_file
          SetupCommand.run_setup(args, stdin: stdin, stdout: stdout,
            gateway_continues: gateway_continues)
        end

        # 返回 0 表示 setup 完整提交且校验通过；取消、EOF、无 TTY 与提交失败
        # 都按 SetupCommand 自己的退出码原样返回。
        def enter(ctx : Config::PathContext, stdin : IO, stdout : IO,
                  gateway_continues : Bool, env_file : String? = nil,
                  no_env_file : Bool = false) : Int32
          Log.info { "config missing: #{ctx.config_path}; entering setup" }
          runner.call(ctx, stdin, stdout, gateway_continues, env_file, no_env_file)
        end
      end
    end
  end
end
