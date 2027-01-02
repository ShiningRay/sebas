# 命令行入口（design.md §13 platform/cli；M0-WP1 骨架，M0-WP8 加 gateway/crashwrite）
require "log/setup"
require "../config/paths"
require "../config/loader"
require "../config/env"
require "../../agents/pool"
require "../../admin/tui/app"
require "../../routing/binding"
require "./tui_bindings"
require "./setup_command"
require "./first_run_setup"
require "./doctor_command" # sebas doctor 客户端自检（M12.5-WP5 #1059）
require "./accounts_command"
require "./agents_command"
require "./mcp"
require "./hooks_cli_wiring"
require "./cli_errors"
require "./cli_redactor"
require "./cli_context"
require "./cli_args"
require "./cli_output"
require "./cli_help"
require "./cli_ipc"
require "./cli_ipc_command"
require "./cli_p0_catalog"
require "./cli_p1_catalog"
require "../update/supervisor_contract"
require "../update/supervisor_state"
require "../update/supervisor_runtime"
require "../update/managed_root"

module Sebas
  module Platform
    module CLI
      extend self
      Log = Sebas::Log.for("cli")

      # 日志源绑定：Sebas::Log 的源是 "sebas"，子模块经实例方法
      # Sebas::Log.for("layer") 派生为 "sebas.layer"。Log::Builder.matches 按整段
      # 前缀匹配（"sebas" 不匹配 "sebas.cli"），只绑 "sebas" 会让所有子源日志被
      # 静默丢弃——配置拒启、连接失败、健康变化一律无输出。
      DEFAULT_LOG_SOURCES = "sebas,sebas.*"

      # ameba:disable Metrics/CyclomaticComplexity — 顶层子命令分派，分支即命令本身
      def run(args = ARGV, stdin : IO = STDIN, stdout : IO = STDOUT,
              stderr : IO = STDERR) : Int32
        setup_logging

        global_config, rest =
          begin
            extract_global_config(args)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end

        case rest.first?
        when nil
          print_help(stdout)
          0
        when "help"
          if sub = rest[1]?
            if text = CommandCatalog.help_text([sub] + rest[2..])
              stdout.puts text
            else
              print_help(stdout)
            end
          else
            print_help(stdout)
          end
          0
        when "--help", "-h"
          print_help(stdout)
          0
        when "version", "--version", "-v"
          stdout.puts "sebas #{::Sebas.version_string}"
          0
        when "gateway"
          run_gateway(rest[1..], stdin, stdout, global_config)
        when "supervisor"
          run_supervisor(rest[1..], global_config, stdout, stderr)
        when "tui"
          run_tui(rest[1..], stdin, stdout, global_config)
        when "setup"
          SetupCommand.run_setup(with_global_config(rest[1..], global_config), stdin, stdout)
        when "doctor"
          DoctorCommand.run(rest[1..], global_config, stdin, stdout, stderr)
        when "plugin"
          run_plugin(rest[1..], global_config)
        when "crashwrite"
          run_crashwrite(rest[1..])
        when "mcp"
          run_mcp(rest[1..], global_config)
        when "hooks"
          run_hooks(rest[1..], global_config, stdin, stdout, stderr)
        when "accounts"
          run_accounts(rest[1..], global_config, stdin, stdout, stderr)
        when "agents"
          if rest[1]? == "import"
            run_agents(rest[1..], global_config)
          else
            run_new_command(rest, global_config, stdin, stdout, stderr)
          end
        else
          run_new_command(rest, global_config, stdin, stdout, stderr)
        end
      end

      # 新 CLI 命令树分派（M12.5-WP1 #1055）：接受全局 flag 位于命令前/后由
      # 各命令 parser 统一解析；未知命令退出 2 + 候选建议（stderr 单行 JSON）。
      # ameba:disable Metrics/CyclomaticComplexity — 顶层新命令分派/帮助解析
      private def run_new_command(tokens : Array(String), global_config : String?,
                                  stdin : IO, stdout : IO, stderr : IO) : Int32
        prefix = [] of String
        command : String? = nil
        help_before = false
        index = 0
        while index < tokens.size
          token = tokens[index]
          if token == "--"
            index += 1
            command = tokens[index]?
            index += 1 if command
            break
          elsif token == "--help" || token == "-h"
            prefix << token
            help_before = true
            index += 1
          elsif Args.leading_option?(token)
            prefix << token
            name = token.split('=', 2)[0]
            spec = Args.find_spec(name, Args::COMMON_FLAGS)
            if spec && spec.takes_value? && !token.includes?('=')
              value = tokens[index + 1]?
              if value.nil? || (value.starts_with?("-") && value != "-")
                return write_cli_error(stderr, Error.usage("option #{name} requires a value", command: "sebas"))
              end
              prefix << value
              index += 2
            else
              index += 1
            end
          elsif token.starts_with?("-") && token != "-"
            name = token.split('=', 2)[0]
            return write_cli_error(stderr, Error.usage("unknown option: #{name}", command: "sebas"))
          else
            command = token
            index += 1
            break
          end
        end
        after = index < tokens.size ? tokens[index..] : [] of String
        unless command
          if help_before
            print_help(stdout)
            return 0
          end
          return write_cli_error(stderr, Error.usage("missing command", command: "sebas"))
        end
        if help_before && command != "ipc"
          if text = CommandCatalog.help_text([command])
            stdout.puts text
            return 0
          end
        end
        if command == "accounts" && AccountsCommand.list_command?(prefix + after)
          return run_accounts(prefix + after, global_config, stdin, stdout, stderr)
        end
        if CommandCatalog.legacy_command?(command) &&
           !(command == "agents" && after.first? != "import")
          return write_cli_error(stderr, Error.usage(
            "new CLI options cannot be combined with legacy command '#{command}'", command: command))
        end
        if command != "ipc" && CommandCatalog.handler(command) && (after.includes?("--help") || after.includes?("-h"))
          words = [] of String
          after.each do |arg|
            break if arg.starts_with?("-")
            words << arg
            break if words.size >= 2
          end
          text = if words.empty?
                   CommandCatalog.help_text([command])
                 else
                   CommandCatalog.help_text([command] + words) || CommandCatalog.help_text([command, words.first])
                 end
          if text
            stdout.puts text
            return 0
          end
        end
        begin
          if command == "ipc"
            IpcCommand.run(prefix + after, stdin, stdout, stderr, global_config)
          elsif handler = CommandCatalog.handler(command)
            handler.call(prefix + after, global_config, stdin, stdout, stderr)
          else
            candidates = CommandCatalog.suggestions(command)
            detail = candidates.empty? ? "no candidates" : "did you mean: #{candidates.join(", ")}?"
            raise Error.usage("unknown command: #{command}", command: command, detail: detail)
          end
        rescue ex : Error
          ex.command = command if ex.command.empty?
          ex.write(stderr)
          ex.exit_code
        rescue ex : ::Exception
          err = Error.ipc("command failed", command: command, detail: ex.message.to_s)
          err.write(stderr)
          err.exit_code
        end
      end

      private def write_cli_error(stderr : IO, error : Error) : Int32
        error.write(stderr)
        error.exit_code
      end

      # 日志统一写 STDERR：正常输出（help/version）与诊断流分离，拒启原因不会被误当正文。
      # :nodoc:
      # 测试注入点：默认 STDERR；改用 sync 派发保证短命进程退出前日志已落盘。
      class_property log_io : IO = STDERR

      # :nodoc:
      # 供测试在换回 io 后重建全局绑定（只换 log_io 字段不会重绑已注册的
      # ::Log 后端——后端在 setup 时已固化，必须重新执行一次 setup）。
      def reset_logging : Nil
        setup_logging
      end

      private def setup_logging : Nil
        backend = ::Log::IOBackend.new(io: log_io, dispatcher: :sync)
        ::Log.setup_from_env(default_sources: DEFAULT_LOG_SOURCES, default_level: :info, backend: backend)
      end

      # #223：`gateway` / `tui` / `plugin` 三处共用——读 `.env` 并注入进程 ENV。
      # 坏文件拒启（返回 false），错误由调用方保持原样（带行号，不含值）。
      private def load_env_file(path : Path?) : Bool
        Config::Env.load_path(path)
        true
      rescue ex : Config::ConfigError
        Log.error { ex.message.to_s }
        false
      end

      # `sebas tui` 的路径上下文 + 配置加载（#223：含 `.env`）。返回 nil
      # 表示已打印可读错误、调用方直接返回退出码 1。
      # `setup` 非 nil 时（仅 tui）配置缺席先进入首次 setup；第三个返回值表示
      # setup 已完成，调用方应直接结束而不是继续要求 discovery。
      private def resolve_tui_context(explicit_config : String?,
                                      setup : {IO, IO, Bool}? = nil) : {Config::PathContext, Config::Config, Bool}?
        ctx =
          begin
            Config::PathContext.resolve(explicit_config, cwd: Path[Dir.current])
          rescue ex : Config::ConfigError
            Log.error { ex.message.to_s }
            return
          end

        # TUI 本身不用密钥，但配置里 `${VAR}` 的展开与未展开守卫必须与
        # gateway 同口径，否则「gateway 能起、tui 报 unresolved」会误导排障。
        return unless load_env_file(ctx.env_file)

        setup_ran = false
        unless File.exists?(ctx.config_path)
          if setup
            setup_in, setup_out, gateway_continues = setup
            return unless FirstRunSetup.enter(ctx, setup_in, setup_out, gateway_continues) == 0
            setup_ran = true
          else
            Log.error { "config not found: #{ctx.config_path}" }
            return
          end
        end

        config =
          begin
            Config::Loader.load(ctx.config_path, config_dir: ctx.config_dir)
          rescue ex : Config::ConfigError
            Log.error { "config rejected: #{ex.message}" }
            return
          end
        {ctx, config, setup_ran}
      end

      # 对话式 TUI（M6.5-WP7 #270）：按与 gateway 相同的路径上下文解析
      # discovery，保证 `sebas tui` 连的就是本机正在跑的那个 gateway。
      # 未启动 gateway 时明确报错而不是静默等一个不存在的 socket。
      # stdin/stdout 可注入，供 spec 用管道模拟终端；生产走 STDIN/STDOUT。
      def run_tui(args : Array(String), stdin : IO = STDIN, stdout : IO = STDOUT,
                  global_config : String? = nil) : Int32
        explicit_config =
          begin
            command_config(args, global_config)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end

        resolved = resolve_tui_context(explicit_config, {stdin, stdout, false})
        return 1 unless resolved
        ctx, config, setup_ran = resolved
        return 0 if setup_ran # setup 已打印下一步（含先启动 gateway）
        data_dir = ctx.with_data_dir(config.gateway.data_dir).data_dir
        discovery_path = data_dir / "ipc" / "discovery.json"
        unless File.exists?(discovery_path)
          Log.error do
            "gateway discovery not found: #{discovery_path}; start `sebas gateway` first"
          end
          return 1
        end

        # 一键启动要落到一个可输入的空会话（#571 零 binding 默认化）：
        # 缺省 agent 由 TuiBindings 单点解析（显式 binding > main > 唯一 agent），
        # 多 agent 且无 main 时报错列出候选与 `--agent` 用法，不静默挑一个。
        peer =
          begin
            arg_value(args, "--peer") || TuiBindings::DEFAULT_PEER
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        only_agent =
          begin
            arg_value(args, "--agent")
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        agent = resolve_tui_agent(config, peer, only_agent)
        return 1 unless agent

        session_key = ::Sebas::Agents.session_key(agent, TuiBindings::ACCOUNT, TuiBindings::CHANNEL, peer)
        # 多 agent 预登记：全部配置 agent 各登记一条 TUI 会话（--agent 时只登记该条）；
        # App 侧再用 `agents.list` 求交，已归档/消失的 agent 只降级该条。
        session_keys = TuiBindings.session_keys(config, peer, only_agent)
        # discovery 文件存在 ≠ gateway 可达：进程被强杀后文件会残留，此时连不上有
        # 两种表现（端口无人监听 → Socket::ConnectError；文件被截断/旧格式 → KeyError
        # 或 JSON 解析错误）。两种都要降级成可操作提示，不能把 Crystal 堆栈抛给用户。
        begin
          ::Sebas::Admin::TUI::App.run(discovery_path.to_s, stdin: stdin, stdout: stdout,
            session_key: session_key, session_keys: session_keys)
        rescue ex : ::Socket::ConnectError | ::KeyError | ::JSON::ParseException
          Log.error do
            "gateway not reachable at #{discovery_path}: #{ex.message}; start `sebas gateway` first"
          end
          1
        end
      end

      # `--agent` 显式限定先校验存在性；否则走 TuiBindings 的零配置默认
      # （显式 binding > main > 唯一 agent）。nil 表示已记录错误、调用方返回 1。
      private def resolve_tui_agent(config : Config::Config, peer : String,
                                    only_agent : String?) : String?
        if only_agent && !config.agents.has_key?(only_agent)
          Log.error do
            "unknown agent: #{only_agent}; configured agents: #{config.agents.keys.sort!.join(", ")}"
          end
          return
        end
        only_agent || TuiBindings.resolve(config, peer)
      rescue ex : TuiBindings::ResolveError
        Log.error { ex.message.to_s }
        nil
      end

      # 常驻监督器（self-update.md §7–§8，M13-WP3 #1143）：白名单参数与绝对 cwd 写入
      # launch.json；校验受管根登记与 current 后按 pending 决策启动版本目录内的 gateway；
      # 仅子进程退出 75 且 pending staged/draining 时切目标版本；信号转发给当前子进程。
      private def run_supervisor(args : Array(String), global_config : String? = nil,
                                 stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
        if args == ["--help"] || args == ["-h"]
          stdout.puts "usage: sebas supervisor [--config PATH | -c PATH] [--env-file PATH | --no-env-file]"
          return 0
        end
        effective = args
        unless args.includes?("--config") || args.includes?("-c")
          effective = ["--config", global_config] + args if global_config
        end
        parsed = begin
          Update::SupervisorContract.parse_args(effective)
        rescue ex : Update::UpdateError
          Log.error { ex.message.to_s }
          return 2
        end
        explicit_config : String? = nil
        env_file : String? = nil
        index = 0
        while index < parsed.size
          case parsed[index]
          when "--config", "-c"
            explicit_config = parsed[index + 1]
            index += 2
          when "--env-file"
            env_file = parsed[index + 1]
            index += 2
          when "--no-env-file"
            index += 1
          else
            index += 1
          end
        end
        ctx = begin
          Config::PathContext.resolve(explicit_config, cwd: Path[Dir.current], env_file: env_file)
        rescue ex : Config::ConfigError
          Log.error { ex.message.to_s }
          return 1
        end
        root = begin
          Update::ManagedRoot.resolve(nil, ctx.home)
        rescue ex : Update::UpdateError
          Log.error { ex.message.to_s }
          return 1
        end
        cwd = Path[Dir.current].expand.to_s
        begin
          Update::SupervisorContract.write_launch(root, cwd, parsed)
          Update::ManagedRoot.load_marker(root)
          unless Update::StateStore.read_current(root)
            raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
              "updates/current.json missing; supervisor refuses to start")
          end
        rescue ex : Update::UpdateError
          Log.error { ex.message.to_s }
          return 1
        end
        exe_name = {% if flag?(:windows) %} "sebas.exe" {% else %} "sebas" {% end %}
        runtime = Update::SupervisorRuntime.new(
          root, System.hostname, cwd, parsed,
          ->(version : String) { (root / "versions" / version / exe_name).to_s },
          Update::SupervisorRuntime.default_spawn)
        runtime.alert = ->(message : String) { Log.error { message }; nil }
        Process.on_terminate do |_reason|
          runtime.forward_signal(::Signal::TERM)
        end
        runtime.run
      end

      # 常驻网关（M0-WP8 装配；M5.0-WP3 路径上下文）：先构造路径上下文（home/
      # 配置文件/数据目录，sebas-home.md §2），再 fail-fast 缺配置 → 加载（配置
      # 目录作相对资源校验基准）→ 数据目录补全与告警 → Gateway 装配。
      # #223：`.env` 在配置加载前注入（默认 `<home>/.env`；`--env-file` 覆盖，
      # `--no-env-file` 关闭），热更新时与 config.yaml 同管线。
      private def run_gateway(args : Array(String), stdin : IO = STDIN, stdout : IO = STDOUT,
                              global_config : String? = nil) : Int32
        explicit_config, explicit_env_file, no_env_file =
          begin
            {command_config(args, global_config),
             arg_value(args, "--env-file"), args.includes?("--no-env-file")}
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        if no_env_file && explicit_env_file
          Log.error { "--env-file and --no-env-file are mutually exclusive" }
          return 1
        end

        ctx =
          begin
            Config::PathContext.resolve(explicit_config, cwd: Path[Dir.current], env_file: explicit_env_file)
          rescue ex : Config::ConfigError
            Log.error { ex.message.to_s } # 空白 SEBAS_HOME 等解析期错误：拒启，不回退
            return 1
          end

        env_overlay, env_warnings =
          begin
            Config::Env.load_path(no_env_file ? nil : ctx.env_file)
          rescue ex : Config::ConfigError
            Log.error { ex.message.to_s }
            return 1
          end
        env_warnings.each { |warning| Log.warn { warning } }

        unless File.exists?(ctx.config_path)
          # 首次启动不拿「没配置」当拒启：进入同一套 setup 向导；成功提交后继续
          # 这次的 gateway 启动（用户本来要的就是启动）。非 TTY 由 setup 自己拒。
          status = FirstRunSetup.enter(ctx, stdin, stdout, gateway_continues: true,
            env_file: first_run_env_file(ctx, no_env_file), no_env_file: no_env_file)
          return 1 unless status == 0
          stdout.puts "配置已就绪，继续启动 gateway。"
        end
        config = Config::Loader.load(ctx.config_path, config_dir: ctx.config_dir)
        ctx = ctx.with_data_dir(config.gateway.data_dir)
        ctx.warnings.each { |warning| Log.warn { warning } } # 旧布局回退 / POSIX 权限过宽
        effective_env_file = no_env_file ? nil : ctx.env_file.try(&.to_s)
        managed_root = Update::SupervisorContract.detect_root(nil, ctx.home)
        gateway = Gateway.new(config, ctx.data_dir, ctx.config_path.to_s, resilient_providers: true,
          env_file: effective_env_file, env_overlay: env_overlay) do |agent, api_key|
          GatewaySecrets.default_provider(agent, api_key)
        end
        gateway.managed_root = managed_root
        gateway.wire_update_gate!
        # #607：技能库根与 PathContext.home 同源。Gateway 构造期经 HomeResolver 读
        # **进程 ENV**，此时 `.env` 已由上面的 `Env.load_path` 注入；用户只在
        # `.env` 里写 `SEBAS_HOME` 时，技能根会走 `.env` 而 data_dir/vault 走
        # `ctx.home`，同一份应用根解析成两个值。用启动期结论覆盖，消除时序二义性。
        gateway.use_default_skills_root(ctx.home)
        GatewayPidFile.write(ctx.data_dir) # pid 文件：运维定位用（见 gateway_pid_file.cr）
        # 受控重启退出接线（M13-WP3 #1143）：排空完成后走既有 shutdown 并退出 75。
        gateway.update_exit_handler = ->(code : Int32) do
          gateway.shutdown
          GatewayPidFile.remove(ctx.data_dir)
          exit(code)
        end
        gateway.run
        # 优雅停机（INT/TERM → Gateway#shutdown，含 pid 清理）；run 返回后接管，
        # 启动窗口内 Ctrl-C 仍立即终止。重复信号不再重复清理。
        shutdown_once = Atomic(Bool).new(false)
        Process.on_terminate do
          unless shutdown_once.swap(true)
            gateway.shutdown
            GatewayPidFile.remove(ctx.data_dir)
            exit(0)
          end
        end
        sleep # 常驻
        0
      rescue ex : Config::ConfigError
        Log.error { "config rejected: #{ex.message}" } # 失败即拒启（M0-WP2 验收）
        1
      end

      # gateway 的 --env-file / --no-env-file 原样传给自动转入的 setup，避免首启
      # 路径丢掉调用方显式选择的 .env 口径。
      private def first_run_env_file(ctx : Config::PathContext, no_env_file : Bool) : String?
        no_env_file ? nil : ctx.env_file.try(&.to_s)
      end

      # 强杀演练写入器（M0-WP8）：写 intent+task+checkpoint 后挂起，等待被 taskkill /F
      private def run_crashwrite(args : Array(String)) : Int32
        store_path = args[0]? || "crash.db"
        store = Store::Store.new(store_path)
        STDERR.puts "DBG store opened #{store.path}"
        store.record_intent("evt-crash", "message", %({"event_id": "evt-crash"}))
        task = store.create_task("turn:evt-crash", "turn", payload: %({"event_id": "evt-crash"}))
        store.checkpoint(task.id, 1)
        puts "READY"
        STDOUT.flush
        sleep 120.seconds # 等待父进程强杀
        store.close
        0
      end

      # 取 flag 的值：支持多别名（--config / -c），按声明顺序取第一个出现的。
      # 先逐个校验所有出现的别名 —— 任一缺值即报错，不允许被先命中的别名绕过
      # （`--config valid.yaml -c` 也必须报错）；「用户传了参数却静默跑另一个
      # 文件」是最误导的失败模式。
      private def arg_value(args : Array(String), *flags : String) : String?
        selected = nil
        flags.each do |flag|
          idx = args.index(flag)
          next unless idx
          value = args[idx + 1]?
          raise ArgumentError.new("option #{flag} requires a value") if value.nil? || value.starts_with?("-")
          selected ||= value
        end
        selected
      end

      # `sebas --config <path> <command>` 的全局配置选项（`-c` 为别名）。只消费
      # 命令名之前的选项并返回 {显式配置, 其余参数}；缺值与后随选项（以 '-' 开头）
      # 报错，与子命令 arg_value 同口径。子命令内继续支持原有 `--config` 写法。
      private def extract_global_config(args : Array(String)) : {String?, Array(String)}
        global_config : String? = nil
        index = 0
        while index < args.size
          arg = args[index]
          break unless arg == "--config" || arg == "-c"
          value = args[index + 1]?
          raise ArgumentError.new("option #{arg} requires a value") if value.nil? || value.starts_with?("-")
          global_config ||= value
          index += 2
        end
        remaining = index >= args.size ? [] of String : args[index..]
        {global_config, remaining}
      end

      # setup 从左到右解析选项、后者覆盖前者：全局配置放最前，子命令内的
      # `--config` / `-c` 仍可覆盖全局值。gateway/tui/accounts/mcp/plugin 显式接收
      # global_config，并统一采用「命令内优先，未给时回退全局」的口径。
      private def with_global_config(args : Array(String), global_config : String?) : Array(String)
        global_config ? ["--config", global_config] + args : args
      end

      # 命令内 `--config` / `-c` 优先；未给时回退全局配置。
      private def command_config(args : Array(String), global_config : String?) : String?
        arg_value(args, "--config", "-c") || global_config
      end

      # 从子命令参数中摘出 `--config` / `-c` 并保留其余位置参数，供 accounts /
      # mcp / plugin 这类把子命令及位置参数原样转交的命令使用；任一出现缺值即报错。
      private def strip_config_args(args : Array(String)) : {String?, Array(String)}
        selected : String? = nil
        remaining = [] of String
        index = 0
        while index < args.size
          arg = args[index]
          if arg == "--config" || arg == "-c"
            value = args[index + 1]?
            raise ArgumentError.new("option #{arg} requires a value") if value.nil? || value.starts_with?("-")
            selected ||= value
            index += 2
          else
            remaining << arg
            index += 1
          end
        end
        {selected, remaining}
      end

      private def run_accounts(args : Array(String), global_config : String? = nil,
                               stdin : IO = STDIN, stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
        local_config, cleaned_args =
          begin
            strip_config_args(args)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        explicit_config = local_config || global_config

        if AccountsCommand.list_command?(cleaned_args)
          if cleaned_args.includes?("--help") || cleaned_args.includes?("-h")
            return AccountsCommand.run_list(cleaned_args, explicit_config, stdin, stdout, stderr)
          end
          resolved = resolve_tui_context(explicit_config)
          return 1 unless resolved
          return AccountsCommand.run_list(cleaned_args, explicit_config, stdin, stdout, stderr)
        end

        resolved = resolve_tui_context(explicit_config)
        return 1 unless resolved
        ctx, config, _ = resolved
        data_dir = ctx.with_data_dir(config.gateway.data_dir).data_dir
        AccountsCommand.run(cleaned_args, data_dir, ctx.config_path, ctx.config_dir)
      end

      private def run_agents(args : Array(String), global_config : String? = nil) : Int32
        local_config, cleaned_args =
          begin
            strip_config_args(args)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        explicit_config = local_config || global_config
        resolved = resolve_tui_context(explicit_config)
        return 1 unless resolved
        ctx, config, _ = resolved
        data_dir = ctx.with_data_dir(config.gateway.data_dir).data_dir
        AgentsCommand.run(cleaned_args, data_dir)
      end

      private def run_mcp(args : Array(String), global_config : String? = nil) : Int32
        local_config, cleaned_args =
          begin
            strip_config_args(args)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        explicit_config = local_config || global_config

        # token 子命令只写 vault、servers 只读 IPC 发现文件，均不依赖完整配置：未显式给配置
        # 且默认配置不存在时直接取 <home>/data，免得为了 seed token 或查只读状态先搭 config。
        home = Config::HomeResolver.resolve_home(ENV["SEBAS_HOME"]?, nil, Path[Dir.current])
        default_config = home / "config.yaml"
        data_dir =
          if (cleaned_args.first? == "token" || cleaned_args.first? == "servers") && explicit_config.nil? && !File.exists?(default_config)
            home / "data"
          else
            resolved = resolve_tui_context(explicit_config)
            return 1 unless resolved
            ctx, config, _ = resolved
            ctx.with_data_dir(config.gateway.data_dir).data_dir
          end
        McpCommand.run(cleaned_args, data_dir)
      end

      private def print_help(stdout : IO = STDOUT) : Nil
        stdout.puts "sebas #{::Sebas.version_string} - Crystal multi-account orchestratable personal agent platform"
        stdout.puts
        stdout.puts "Usage:"
        stdout.puts "  sebas [--config config.yaml] <command> ...  Global config path (-c is an alias)"
        stdout.puts "  sebas help                          Show this help"
        stdout.puts "  sebas version                       Show version"
        stdout.puts "  sebas gateway [--config config.yaml] [--env-file PATH | --no-env-file]"
        stdout.puts "                                      Run the resident gateway (-c is an alias)"
        stdout.puts "  sebas supervisor [--config config.yaml] [--env-file PATH | --no-env-file]"
        stdout.puts "                                      Run the managed-install supervisor (supervises gateway versions)"
        stdout.puts "  sebas tui [--config config.yaml] [--peer <peer>] [--agent <id>]  Open the conversational TUI"
        stdout.puts "  sebas setup [--config config.yaml]  Interactive first-run wizard (needs a TTY)"
        stdout.puts "  sebas accounts <list|probe|disable|enable|rotate-credential>  Channel accounts via the running gateway"
        stdout.puts "  sebas agents import <path> [--dry-run]  Import AMF batch via the running gateway"
        mcp_subcommands = %w[serve token servers].join("|")
        stdout.puts "  sebas mcp <#{mcp_subcommands}>     MCP server and read-only client admin (help: sebas mcp)"
        stdout.puts HooksCommand::CLI_HELP_LINE
        stdout.puts "  sebas plugin <subcommand>           Plugin lifecycle (help: sebas plugin)"
        stdout.puts "  sebas crashwrite <store-path>       Crash-drill writer (test aid)"
        stdout.puts
        stdout.puts "New CLI commands:"
        CommandCatalog.top_help_lines.each { |line| stdout.puts line }
        P1Catalog.agent_commands.each do |command|
          stdout.puts "  sebas #{command.cli_path} [options]    #{command.summary} (IPC: #{command.ipc})"
        end
        stdout.puts
        stdout.puts "Common options (new CLI commands): --json | --pretty | --jq <filter> | --input <path|-> | --timeout <seconds> | --verbose"
        stdout.puts "Exit codes: 0 ok, 1 IPC error, 2 usage/jq missing, 3 connection/handshake, 4 auth, 5 registered not-found, 6 timeout"
        stdout.puts
        stdout.puts "Home root: default ~/.sebas, overridden by SEBAS_HOME; default config <home>/config.yaml."
        stdout.puts "With no --config and no <home>/config.yaml, a legacy ./config.yaml in the startup"
        stdout.puts "directory is read with a migration warning (one-version fallback)."
        stdout.puts
        stdout.puts "Environment file: ${VAR} references in the config are expanded from the process"
        stdout.puts "environment first, then from <home>/.env (override with --env-file PATH or"
        stdout.puts "SEBAS_ENV_FILE; disable with --no-env-file). Unresolved references refuse startup."
        stdout.puts "Editing .env hot-reloads the same way as config.yaml."
      end
    end
  end
end
