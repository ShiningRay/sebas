require "option_parser"
require "../../log"
require "../config/loader"
require "../../plugins/package"
require "../../plugins/installer"
require "../../plugins/service"
require "../../plugins/dev_watch"
require "../../plugins/runner"
require "../../plugins/benchmark"
require "../../plugins/config_loader"
require "../../plugins/lifecycle_actions"

# `sebas plugin` 命令面（M3-WP6，#18；§12.7/§12.10；演进 P2，#26）：
# pack/dev/validate/bench 为离线开发命令（不需要 gateway 权限与数据目录）；
# install/run-install/enable/disable/upgrade/activate/rollback/uninstall/list/get
# 走 PluginService（装配真实 LifecycleExecutor 与 PluginConfigLoader）——CLI 与
# §9 管理面共用同一 service，不绕过 registry/授权直接改运行目录。
#
# 数据目录与 gateway 同源解析：SEBAS_HOME → --config 加载 → data_dir。
module Sebas
  module Platform
    module CLI
      extend self

      private PLUGIN_HELP = <<-TEXT
        sebas plugin <子命令>
          validate <dir>                    校验开发目录（manifest/白名单/体积）
          pack <dir> [--output <file>]      打包 .sebas-plugin（只收录白名单文件）
          dev <dir>                         开发 watch：改动只影响新调用
          bench <dir> --action <name> [--interpreter <cmd>] [--iterations N] [--warmup N] [--payload JSON]
                                            分解性能测量（启动/解析与加载/handler/capability RTT）
          install <file> [--approve-capabilities]
                                            安装（默认禁用；同版本异摘要拒绝）
          run-install <id> [--version <ver>]
                                            显式重跑幂等 install 生命周期动作
          enable <id> [--approve-capabilities]
          disable <id>
          upgrade <id> <file>               升级：只新增版本，不动指针/配置/数据
          activate <id> <version>           换指针（数据 schema 需迁移时自动排空/检查点）
          rollback <id> <version>
          uninstall <id> [--purge --yes] [--config-root <dir>]
          list | get <id>

        数据目录与 gateway 同源：SEBAS_HOME（缺省 ~/.sebas）→ config 的 gateway.data_dir。
        pack/validate/dev/bench 纯离线，不需要配置。
        TEXT

      def run_plugin(args : Array(String), global_config : String? = nil) : Int32
        local_config, cleaned_args =
          begin
            strip_config_args(args)
          rescue ex : ArgumentError
            STDERR.puts "FAIL: #{ex.message}"
            return 1
          end
        explicit_config = local_config || global_config

        sub = cleaned_args.first?
        case sub
        when nil, "help", "--help", "-h"
          puts PLUGIN_HELP
          0
        when "validate" then plugin_validate(cleaned_args[1..])
        when "pack"     then plugin_pack(cleaned_args[1..])
        when "dev"      then plugin_dev(cleaned_args[1..])
        when "bench"    then plugin_bench(cleaned_args[1..])
        when "list"     then plugin_list(cleaned_args[1..], explicit_config)
        else                 plugin_lifecycle(cleaned_args, explicit_config)
        end
      end

      private def plugin_validate(args : Array(String)) : Int32
        dir = args[0]?
        unless dir
          STDERR.puts "usage: sebas plugin validate <dir>"
          return 1
        end
        begin
          manifest_text = File.read(Path[dir] / "manifest.json", encoding: "UTF-8")
          manifest = Plugins::Manifest.parse(manifest_text)
          multi = manifest.features.try(&.includes?(Plugins::MultiFile::MULTI_FILE_FEATURE)) || false
          names = Dir.children(dir).sort
          allowed = Plugins::Package::WHITELIST.dup
          allowed = allowed + ["lib"] if multi
          dev_dirs = %w[spec examples]
          extra = names.reject { |name_entry| allowed.includes?(name_entry) || dev_dirs.includes?(name_entry) }
          unless extra.empty?
            STDERR.puts "FAIL: non-whitelist files: #{extra.join(", ")}"
            return 1
          end
          puts "OK #{manifest.id} #{manifest.version} (#{names.join(", ")})"
          0
        rescue e : Plugins::ManifestError | Plugins::PackageError
          STDERR.puts "FAIL: #{e.message}"
          1
        end
      end

      # 离线分解性能测量（演进 P2，#26；plugin-evolution.md §3.2）：
      # 实测组装、进程启动、脚本解析与依赖加载增量、handler 执行与 capability RTT。
      # 禁止用 bench 反复触发 install/enable/disable/upgrade 生命周期动作。
      private def plugin_bench(args : Array(String)) : Int32
        dir = args[0]?
        unless dir
          STDERR.puts "usage: sebas plugin bench <dir> --action <name> [--interpreter <cmd>] [--iterations N] [--warmup N] [--payload JSON]"
          return 1
        end
        action : String? = nil
        interpreter = ENV["SEBAS_PLUGIN_INTERPRETER"]? || "mruby"
        iterations = 5
        warmup = 1
        payload_json = "{}"
        OptionParser.parse(args[1..]) do |option_parser|
          option_parser.on("--action NAME", "action to benchmark") { |v| action = v }
          option_parser.on("--interpreter CMD", "interpreter command") { |v| interpreter = v }
          option_parser.on("--iterations N", "measured runs (default 5)") { |v| iterations = v.to_i }
          option_parser.on("--warmup N", "warmup runs (default 1)") { |v| warmup = v.to_i }
          option_parser.on("--payload JSON", "request payload JSON") { |v| payload_json = v }
        end
        action_name = action
        unless action_name
          STDERR.puts "FAIL: --action is required"
          return 1
        end
        manifest = Plugins::Manifest.parse(File.read(Path[dir] / "manifest.json", encoding: "UTF-8"))
        if Plugins::LIFECYCLE_ACTIONS.includes?(action_name)
          STDERR.puts "FAIL: refusing to benchmark lifecycle action '#{action_name}'"
          return 1
        end
        unless manifest.declares_action?(action_name)
          STDERR.puts "FAIL: plugin '#{manifest.id}' does not declare action '#{action_name}'"
          return 1
        end
        loaded = Plugins::LoadedPlugin.new(Path[dir], manifest)
        runner = Plugins::Runner.new(parse_interpreter_command(interpreter))
        bench = Plugins::PluginBenchmark.new(runner)
        report = bench.measure(loaded, action_name, payload: JSON.parse(payload_json),
          iterations: iterations, warmup: warmup)
        puts report.to_pretty_json
        0
      rescue e : OptionParser::Exception | Plugins::ManifestError | Plugins::MultiFileError | Plugins::RunnerError | Plugins::LifecycleError | JSON::ParseException | ArgumentError | File::Error
        STDERR.puts "FAIL: #{e.message}"
        1
      end

      # 跨平台解释器命令拆分：若整个字符串指向实际存在的可执行文件（如 Windows
      # `C:\Program Files\mruby\mruby.exe`），整条保留为单一可执行路径；否则支持
      # 单/双引号包裹参数（不因路径空格截断）。
      def parse_interpreter_command(raw : String) : Array(String)
        trimmed = raw.strip
        return ["mruby"] if trimmed.empty?
        return [trimmed] if File.file?(trimmed)

        tokens = [] of String
        current = String::Builder.new
        quote : Char? = nil
        in_token = false
        trimmed.each_char do |char|
          if q = quote
            if char == q
              quote = nil
            else
              current << char
            end
          elsif char == '"' || char == '\''
            quote = char
            in_token = true
          elsif char.whitespace?
            if in_token
              tokens << current.to_s
              current = String::Builder.new
              in_token = false
            end
          else
            current << char
            in_token = true
          end
        end
        tokens << current.to_s if in_token
        tokens.empty? ? ["mruby"] : tokens
      end

      private def plugin_pack(args : Array(String)) : Int32
        dir = args[0]?
        unless dir
          STDERR.puts "usage: sebas plugin pack <dir> [--output <file>]"
          return 1
        end
        output = "plugin.sebas-plugin"
        OptionParser.parse(args) do |option_parser|
          option_parser.on("--output FILE", "output path") { |v| output = v }
        end
        begin
          id, version = Plugins::Package.pack(Path[dir], output)
          puts "packed #{id} #{version} → #{output}"
          0
        rescue e : Plugins::PackageError | Plugins::ManifestError
          STDERR.puts "FAIL: #{e.message}"
          1
        end
      end

      private def plugin_dev(args : Array(String)) : Int32
        dir = args[0]?
        unless dir
          STDERR.puts "usage: sebas plugin dev <dir>"
          return 1
        end
        begin
          watch = Plugins::DevWatch.new(Path[dir])
          puts "watching #{dir} (changes only affect new calls)"
          watch.run do |diff|
            puts "[reload] #{diff.join(", ")}"
          end
          0
        rescue e : ArgumentError
          STDERR.puts "FAIL: #{e.message}"
          1
        end
      end

      private def plugin_list(args : Array(String), explicit_config : String? = nil) : Int32
        with_service(args, explicit_config) do |service|
          rows = service.list
          if rows.empty?
            puts "(no plugins installed)"
          else
            rows.each do |row|
              state = row[:enabled] ? "enabled" : "disabled"
              puts "#{row[:id]}  active=#{row[:active] || "-"}  #{state}  versions=#{row[:versions].join(",")}  caps=#{row[:approved_capabilities].join(",")}"
            end
          end
          0
        end
      end

      # 生命周期子命令（install/run-install/enable/disable/upgrade/activate/
      # rollback/uninstall/get）：都需要数据目录。install 的幂等/拒绝语义与
      # 验收行一致；uninstall 的 purge 必须显式 --yes（非交互确认参数）。
      # ameba:disable Metrics/CyclomaticComplexity — 子命令闭集分派，分支即命令面
      private def plugin_lifecycle(args : Array(String), explicit_config : String? = nil) : Int32
        sub = args.first?
        unless sub
          puts PLUGIN_HELP
          return 1
        end
        rest = args[1..]
        purge = false
        confirmed = false
        approve = false
        config_root = nil
        version_opt : String? = nil
        OptionParser.parse(rest) do |option_parser|
          option_parser.on("--purge", "remove config and data") { purge = true }
          option_parser.on("--yes", "non-interactive confirmation") { confirmed = true }
          option_parser.on("--approve-capabilities", "approve manifest capabilities") { approve = true }
          option_parser.on("--config-root DIR", "reference scan root") { |v| config_root = Path[v] }
          option_parser.on("--version VER", "target plugin version") { |v| version_opt = v }
          option_parser.on("--data-dir DIR", "override data dir") { |v| set_plugin_data_dir(Path[v]) }
        end
        positional = strip_flags(rest)
        with_service(rest, explicit_config) do |service|
          case sub
          when "install"
            require_positional!(positional, 1)
            id, version, sha, fresh = service.install(positional[0], approve_capabilities: approve)
            puts "#{fresh ? "installed" : "already-installed"} #{id} #{version} sha256=#{sha[0, 12]} (disabled)"
          when "run-install"
            require_positional!(positional, 1)
            outcome = service.run_install_action(positional[0], version: version_opt)
            if outcome.ok
              puts "install action ok for #{positional[0]}"
            else
              STDERR.puts "FAIL: install action failed (#{outcome.error_code}): #{outcome.error_message}"
              return 1
            end
          when "enable"
            require_positional!(positional, 1)
            service.enable(positional[0], approve)
            puts "enabled #{positional[0]}"
          when "disable"
            require_positional!(positional, 1)
            service.disable(positional[0])
            puts "disabled #{positional[0]}"
          when "upgrade"
            require_positional!(positional, 2)
            version = service.upgrade(positional[0], positional[1])
            puts "upgraded #{positional[0]} → #{version} (staged; activate to switch)"
          when "activate"
            require_positional!(positional, 2)
            result = service.activate(positional[0], positional[1])
            puts "activated #{positional[0]} #{positional[1]}" + (result[:migrated] ? " (migrated)" : "")
          when "rollback"
            require_positional!(positional, 2)
            service.rollback(positional[0], positional[1])
            puts "rolled back #{positional[0]} → #{positional[1]}"
          when "uninstall"
            require_positional!(positional, 1)
            result = service.uninstall(positional[0], purge: purge, confirmed: confirmed,
              config_root: config_root)
            puts "uninstalled #{positional[0]} (purged=#{result[:purged]}; config/data preserved unless purged)"
          when "get"
            require_positional!(positional, 1)
            row = service.list.find { |row| row[:id] == positional[0] }
            if row
              puts row.inspect
            else
              STDERR.puts "FAIL: #{positional[0]} not installed"
              return 1
            end
          else
            puts PLUGIN_HELP
            return 1
          end
          0
        end
      rescue e : OptionParser::Exception
        STDERR.puts "FAIL: #{e.message}"
        1
      end

      private def require_positional!(positional : Array(String), count : Int32) : Nil
        if positional.size < count
          STDERR.puts "FAIL: expected #{count} argument(s), got #{positional.size}"
          exit 1
        end
      end

      private def strip_flags(args : Array(String)) : Array(String)
        value_flags = %w[--data-dir --config-root --version]
        positional = [] of String
        skip = false
        args.each do |item|
          if skip
            skip = false
            next
          end
          if item.starts_with?("--")
            skip = true if value_flags.includes?(item)
            next
          end
          positional << item
        end
        positional
      end

      @@plugin_data_dir : Path? = nil

      private def set_plugin_data_dir(path : Path) : Nil
        @@plugin_data_dir = path
      end

      # 数据目录解析与生产服务装配：显式 --data-dir 优先，否则与 gateway 同源；
      # 装配真实 LifecycleExecutor（解释器来自 config.plugins / SEBAS_PLUGIN_INTERPRETER /
      # 默认 mruby；config_provider 经 PluginConfigLoader 读取 plugin-config/）。
      private def with_service(args : Array(String), explicit_config : String? = nil,
                               & : Plugins::PluginService -> Int32) : Int32
        config : Config::Config? = nil
        data_dir = @@plugin_data_dir
        unless data_dir
          explicit = arg_value(args, "--data-dir")
          ctx = Config::PathContext.resolve(explicit_config, cwd: Path[Dir.current])
          # #223：与 gateway 同源加载 `.env`，否则含 `${VAR}` 的配置在 plugin
          # 子命令里会被未展开占位符守卫拒载。
          return 1 unless load_env_file(ctx.env_file)
          config = File.exists?(ctx.config_path) ? Config::Loader.load(ctx.config_path, config_dir: ctx.config_dir) : nil
          data_dir = if explicit
                       Path[explicit]
                     elsif config
                       ctx.with_data_dir(config.gateway.data_dir).data_dir
                     else
                       ctx.data_dir
                     end
        end
        interp_cmd = resolve_lifecycle_interpreter(config)
        runner = Plugins::Runner.new(interp_cmd)
        executor = Plugins::LifecycleExecutor.new(
          runner,
          config_provider: ->(plugin_id : String) { Plugins::PluginConfigLoader.load(data_dir, plugin_id) }
        )
        yield Plugins::PluginService.new(data_dir, lifecycle: executor)
      rescue e : Plugins::InstallError | Plugins::MigrationError | Plugins::LifecycleError | Plugins::RunnerError | Plugins::PluginConfigError
        STDERR.puts "FAIL: #{e.message}"
        1
      rescue e : Config::ConfigError
        Log.error { e.message.to_s }
        1
      end

      private def resolve_lifecycle_interpreter(config : Config::Config?) : Array(String)
        if env_interp = ENV["SEBAS_PLUGIN_INTERPRETER"]?
          return parse_interpreter_command(env_interp) unless env_interp.strip.empty?
        end
        if cfg = config
          if interp = cfg.plugins.interpreter
            args = cfg.plugins.interpreter_args || [] of String
            return [interp] + args
          end
        end
        ["mruby"]
      end
    end
  end
end
