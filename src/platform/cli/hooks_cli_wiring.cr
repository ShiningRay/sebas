require "./hooks_command"

# `sebas hooks` 顶层 CLI 接线（M12.2-WP1 #1026）：与 mcp token 同口径解析
# 数据目录；未显式配置且默认 config 不存在时直接用 <home>/data，不要求
# gateway 运行或先搭配置。
module Sebas
  module Platform
    module CLI
      private def run_hooks(args : Array(String), global_config : String? = nil,
                            stdin : IO = STDIN, stdout : IO = STDOUT,
                            stderr : IO = STDERR) : Int32
        local_config, cleaned_args =
          begin
            strip_config_args(args)
          rescue ex : ArgumentError
            Log.error { ex.message.to_s }
            return 1
          end
        explicit_config = local_config || global_config
        home = Config::HomeResolver.resolve_home(ENV["SEBAS_HOME"]?, nil, Path[Dir.current])
        default_config = home / "config.yaml"
        data_dir =
          if explicit_config.nil? && !File.exists?(default_config)
            home / "data"
          else
            resolved = resolve_tui_context(explicit_config)
            return 1 unless resolved
            ctx, config, _ = resolved
            ctx.with_data_dir(config.gateway.data_dir).data_dir
          end
        HooksCommand.run(cleaned_args, data_dir, nil, stdin, stdout, stderr)
      end
    end
  end
end
