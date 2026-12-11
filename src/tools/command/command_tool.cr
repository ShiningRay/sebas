require "./runner"
require "./render"
require "../registry"
require "../../orchestration/approvals/command_rules"
require "../../platform/config/schema"

module Sebas
  module Tools
    module Command
      # command.exec 工具适配（M8.4-WP2 #497）：把调用参数落到受控执行器。
      #
      # 归属：NetWrite + Irreversible——执行一次即可能改变外部世界且不可回滚，
      # 走 L3 审批门（Executor 的 irreversible_gate），审批凭证随
      # EffectsLedger 条目回写（契约 §7/§9）。
      class CommandTool < Tool
        def initialize(@config : ::Sebas::Platform::Config::CommandConfig,
                       @workspace_root : String)
          super("command.exec",
            "Execute a command in the workspace (argv mode by default; shell only when enabled)",
            ReplaySemantics::Effectful, Risk::High, SideEffect::NetWrite)
        end

        def run(args : JSON::Any, ctx : ToolContext) : ToolResult
          command = args["command"]?.try(&.as_s?)
          return ToolResult.error("command is required") unless command

          unless @config.enabled?
            return ToolResult.error("command.exec is disabled (command.enabled = false)")
          end

          shell = args["shell"]?.try(&.as_bool?) || false
          cwd = args["cwd"]?.try(&.as_s?)
          timeout_ms = args["timeout_ms"]?.try(&.as_i?)
          argv = args["args"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          execute(command, shell, cwd, timeout_ms, argv)
        rescue error : CwdError
          ToolResult.error("invalid cwd: #{error.message}")
        rescue error : SpawnError
          ToolResult.error("command not started: #{error.message}")
        end

        private def execute(command : String, shell : Bool, cwd : String?, timeout_ms : Int32?,
                            argv : Array(String)) : ToolResult
          runner = CommandRunner.new(@workspace_root, @config.max_timeout_ms,
            @config.timeout_ms, @config.max_output_bytes)

          if shell
            return ToolResult.error("shell_disabled: command.shell.enabled = false") unless @config.shell.enabled?
            verdict = ::Sebas::Orchestration::Approvals::CommandRules.evaluate_shell(command)
            return ToolResult.error("command denied: #{verdict.reason}") if verdict.denied?
            result = runner.run_shell(command, cwd, timeout_ms, @config.shell.kind)
          else
            full_argv = [command] + argv
            verdict = ::Sebas::Orchestration::Approvals::CommandRules.evaluate(full_argv)
            return ToolResult.error("command denied: #{verdict.reason}") if verdict.denied?
            unless @config.allowed_commands.empty? ||
                   @config.allowed_commands.includes?(File.basename(command))
              return ToolResult.error("command not allowed: #{command}")
            end
            result = runner.run(command, argv, cwd, timeout_ms)
          end
          format_result(result, shell, command, argv)
        end

        private def format_result(result : Result, shell : Bool, command : String,
                                  argv : Array(String)) : ToolResult
          if error = result.spawn_error
            return ToolResult.error("command not started: #{error}")
          end
          line = shell ? Render.shell_line(command) : Render.argv_line(command, argv)
          flags = [] of String
          flags << "timed_out" if result.timed_out
          flags << "truncated" if result.truncated
          header = "command: #{line}\nexit_code: #{result.exit_code || "unknown"}"
          header += "\nflags: #{flags.join(",")}" unless flags.empty?
          ToolResult.success("#{header}\n--- stdout ---\n#{result.stdout}\n--- stderr ---\n#{result.stderr}")
        end
      end

      # 装配入口：仅当 command.enabled 时注册（未开 = 工具面里没有该工具）。
      # workspace_root 优先取配置，其次运行目录（与 file.write 同口径）。
      def self.register_tool(registry : ::Sebas::Tools::Registry,
                             config : ::Sebas::Platform::Config::CommandConfig) : Nil
        return unless config.enabled?
        root = config.workspace_root || Dir.current
        registry.register(CommandTool.new(config, root))
      end
    end
  end
end
