require "./runner"
require "./render"
require "./concurrency_gate"
require "../registry"
require "../../orchestration/approvals/command_rules"
require "../../platform/config/schema"

module Sebas
  module Tools
    module Command
      # command.exec 工具适配（M8.4-WP2 #497 / M8.4-WP3 #498）：把调用参数落
      # 到受控执行器。
      #
      # 归属：Irreversible——执行一次即可能改变外部世界且不可回滚，走 L3 审批
      # 门（Executor 的 irreversible_gate）；审批凭证随 EffectsLedger 条目回写
      # （契约 §7/§9）。规则闸在审批之前（`preflight`，§6.2），命中即拒且不产生
      # 审批请求。
      class CommandTool < Tool
        # 审批卡摘要的单行上限（§6.1）：超长命令行不在卡片上完整展示，此时
        # 摘要显式标注「仅可拒绝」，由管理面据此收起批准入口。
        MAX_SUMMARY_CHARS = ::Sebas::Orchestration::Approvals::DISPLAY_LIMIT
        DENY_ONLY_MARKER  = ::Sebas::Orchestration::Approvals::TRUNCATION_MARKER

        def initialize(@config : ::Sebas::Platform::Config::CommandConfig,
                       @workspace_root : String)
          super("command.exec",
            "Execute a command in the workspace (argv mode by default; shell only when enabled)",
            ReplaySemantics::Effectful, Risk::High, SideEffect::Irreversible)
        end

        # 命令不复用审批决策 memo（契约 §6.1「不为命令开持久免询问」）：
        # 同一命令重复调用仍需人工裁决。
        def reuses_approval_memo? : Bool
          false
        end

        # 审批前置闸（§6.2：白名单闸 + token 级 hardline 闸，先于 Approvals::Center）。
        def preflight(args : JSON::Any, ctx : ToolContext) : String?
          gate_reason(args)
        end

        # 审批卡摘要（§6.1）：完整命令行 + cwd。argv 形态渲染为 shell-quoted
        # 单行，shell 形态原样展示；超长时标注仅可拒绝。
        def approval_summary(args : JSON::Any) : String
          command = args["command"]?.try(&.as_s?) || "(missing command)"
          shell = args["shell"]?.try(&.as_bool?) || false
          argv = args["args"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          line = shell ? Render.shell_line(command) : Render.argv_line(command, argv)
          display = ::Sebas::Orchestration::Approvals.preview(line, MAX_SUMMARY_CHARS)
          cwd = args["cwd"]?.try(&.as_s?) || "."
          "mode: #{shell ? "shell" : "argv"}\ncwd: #{cwd}\ncommand: #{display}"
        end

        def run(args : JSON::Any, ctx : ToolContext) : ToolResult
          # 双闸：Executor 已跑过 preflight；直接调用（spec/内部路径）时同样
          # fail-closed，避免绕过审批的入口靠调用方自觉。
          if reason = gate_reason(args)
            return ToolResult.fail(reason, "command_denied", ErrorCategory::Permanent)
          end
          command = args["command"].as_s
          shell = args["shell"]?.try(&.as_bool?) || false
          cwd = args["cwd"]?.try(&.as_s?)
          timeout_ms = args["timeout_ms"]?.try(&.as_i?)
          argv = args["args"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          # 并发闸（§12-2）：超限立即拒绝，不排队。占槽与归还夹住整段执行。
          gate = concurrency_gate
          unless gate.try_acquire
            return ToolResult.fail(
              "command_busy: #{gate.active}/#{gate.limit} commands already running (command.max_concurrent)",
              "command_busy", ErrorCategory::Transient)
          end
          begin
            execute(command, shell, cwd, timeout_ms, argv, ctx)
          ensure
            gate.release
          end
        rescue error : CwdError
          ToolResult.fail("invalid cwd: #{error.message}", "invalid_cwd", ErrorCategory::Permanent)
        rescue error : SpawnError
          # 进程未启动=无效应，但瞬态（资源占用）/永久（命令缺失）不可判定
          # ——稳定码不带分类（M10-WP1 盘点）
          ToolResult.fail("command not started: #{error.message}", "command_spawn_failed", nil)
        end

        # 白名单闸 + token 级 hardline 闸（§6.2）。返回 nil = 放行。
        private def gate_reason(args : JSON::Any) : String?
          command = args["command"]?.try(&.as_s?)
          return "command is required" unless command
          unless @config.enabled?
            return "command.exec is disabled (command.enabled = false)"
          end
          shell = args["shell"]?.try(&.as_bool?) || false
          argv = args["args"]?.try(&.as_a?).try(&.compact_map(&.as_s?)) || [] of String
          if shell
            return "shell_disabled: command.shell.enabled = false" unless @config.shell.enabled?
            verdict = ::Sebas::Orchestration::Approvals::CommandRules.evaluate_shell(command)
          else
            verdict = ::Sebas::Orchestration::Approvals::CommandRules.evaluate([command] + argv)
          end
          return "command denied: #{verdict.reason}" if verdict.denied?
          unless shell || @config.allowed_commands.empty? ||
                 @config.allowed_commands.includes?(File.basename(command))
            return "command not allowed: #{command}"
          end
          nil
        end

        # 并发闸（§12-2）：进程级单闸，按配置 `max_concurrent` 创建；上限热更
        # 时换新闸，旧闸计数由在途调用的 ensure 归还，不跨闸混算。
        @@gate : ConcurrencyGate? = nil
        @@gate_limit : Int32 = 0

        private def concurrency_gate : ConcurrencyGate
          if (gate = @@gate) && @@gate_limit == @config.max_concurrent
            gate
          else
            @@gate_limit = @config.max_concurrent
            @@gate = ConcurrencyGate.new(@config.max_concurrent)
          end
        end

        private def execute(command : String, shell : Bool, cwd : String?, timeout_ms : Int32?,
                            argv : Array(String), ctx : ToolContext) : ToolResult
          # 登记表默认取进程内单例（M8.5-WP2 #588）：装配面统一接
          # `Platform::ProcessRegistry.shared`，与插件/MCP 来源同表。
          runner = CommandRunner.new(@workspace_root, @config.max_timeout_ms,
            @config.timeout_ms, @config.max_output_bytes, Platform::ProcessRegistry.shared)
          # owner_ref 由调用方渲染（platform 层不解释）：会话键 + 账号，便于
          # processes.list 定位「谁在跑」。
          owner_ref = "session:#{ctx.session_key}/account:#{ctx.account_id}"
          result = if shell
                     runner.run_shell(command, cwd, timeout_ms, @config.shell.kind, owner_ref)
                   else
                     runner.run(command, argv, cwd, timeout_ms, owner_ref)
                   end
          format_result(result, shell, command, argv)
        end

        private def format_result(result : Result, shell : Bool, command : String,
                                  argv : Array(String)) : ToolResult
          if error = result.spawn_error
            return ToolResult.fail("command not started: #{error}", "command_spawn_failed", nil)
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

      # 装配 + 裁剪一步到位（M8.4-WP3 #498）：**顺序本身就是契约**——先注册
      # 再 restrict_to，`tools.allow` 白名单才能裁掉刚注册的命令工具；反过来
      # 白名单没放行也照样可见。与 Web.apply_face 同一口径。
      def self.apply_face(registry : ::Sebas::Tools::Registry,
                          config : ::Sebas::Platform::Config::CommandConfig,
                          allow : Array(String)) : Nil
        register_tool(registry, config)
        registry.restrict_to(allow)
      end
    end
  end
end
