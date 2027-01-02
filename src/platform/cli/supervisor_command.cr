require "log"
require "process"
require "../config/paths"
require "../update/supervisor_contract"
require "../update/supervisor_state"
require "../update/supervisor_runtime"
require "../update/managed_root"

module Sebas
  module Platform
    module CLI
      # `sebas supervisor` 子命令入口（self-update.md §7–§8，M13-WP3 #1143；自 cli.cr 拆出）：
      # 白名单参数与绝对 cwd 写入 launch.json；校验受管根登记与 current 后按 pending
      # 决策启动版本目录内的 gateway；仅子进程退出 75 且 pending staged/draining 时切
      # 目标版本；信号转发给当前子进程。
      module SupervisorCommand
        extend self
        Log = ::Sebas::Log.for("cli")

        def run(args : Array(String), global_config : String? = nil,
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
      end
    end
  end
end
