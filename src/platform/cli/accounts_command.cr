require "json"
require "../config/loader"
require "../../admin/tui/client"
require "../onboarding/accounts_qr"
require "./cli_args"
require "./cli_context"
require "./cli_errors"
require "./cli_ipc"
require "./cli_output"

# `sebas accounts`（M8.2-WP1 #143）：账号管理面的 CLI 入口。
#
# 口径：
# - 有 gateway 时一律经 IPC（与 TUI/HTTP 同一份语义）；无 gateway 时 list 退化为
#   「按配置列出」，状态标 gateway-offline——宁可显示配置事实，也不假装有运行时状态；
# - 写命令（disable/enable/rotate-credential）必须有 gateway：没有运行时就没有
#   fiber 可停、没有适配器可重建，直接 typed error，不落任何半态；
# - 例外：`create --qr`（M8.8-WP4 #849）与 setup 共用本地落地服务（Landing），
#   不经 gateway——扫码凭据经 onboarding Flow 取得后由 Landing 落 vault/配置；
# - 输出是给人看的表格行，秘密永不回显。
module Sebas
  module Platform
    module CLI
      module AccountsCommand
        Log        = Sebas::Log.for("cli.accounts")
        LIST_USAGE = <<-TEXT
          usage: sebas accounts list [options]

          List channel accounts via the running gateway (accounts.list); when no
          gateway discovery exists, falls back to configured accounts with
          health=gateway-offline. Human output keeps the established TSV rows.
          TEXT

        # M12.5-WP3 #1057：accounts list 双模判定（兼容默认子命令=list 与
        # 全局 flag 位于 list 前后）；其他 accounts 子命令仍走原入口。
        def self.list_command?(args : Array(String)) : Bool
          return true if args.empty?
          index = 0
          while index < args.size
            token = args[index]
            return true if token == "list"
            if token.starts_with?("-") && token != "-"
              spec = Args.find_spec(token.split('=', 2)[0], Args::COMMON_FLAGS)
              return false unless spec
              if spec.takes_value? && !token.includes?('=')
                return false if index + 1 >= args.size
                index += 2
              else
                index += 1
              end
            else
              return false
            end
          end
          false
        end

        # accounts.list 统一输出（WP1 Output/Transport/0–6 退出码）：保留既有
        # 人类 TSV 行（TTY/--pretty），非 TTY/--json 输出与 IPC payload 同形 JSON；
        # 无 discovery 时保留配置兜底（gateway-offline）且不输出凭据真值。
        def self.run_list(args : Array(String), explicit_config : String?,
                          _stdin : IO, stdout : IO, stderr : IO) : Int32
          parsed = ArgParser.new(Args.flags, "accounts.list").parse(args)
          options = Args.global_options(parsed, "accounts.list")
          return print_list_help(stdout) if options.help?
          validate_list_options(parsed, options)
          Jq.ensure_available!("accounts.list") if options.jq
          context = Context.resolve(explicit_config: options.config || explicit_config)
          output_options = OutputOptions.from(options, stdout.tty?, context.no_color?)
          unless File.exists?(context.discovery_path)
            return emit_fallback_list(context, output_options, stdout)
          end
          transport = Transport.new(context, options.timeout, options.verbose?, stderr, command: "accounts.list")
          begin
            response = transport.request("accounts.list", {} of String => ::JSON::Any)
            Output.write_single(response, output_options, stdout, list_renderer, command: "accounts.list")
            ExitCodes::OK
          ensure
            transport.close
          end
        rescue ex : Error
          ex.command = "accounts.list" if ex.command.empty?
          ex.write(stderr)
          ex.exit_code
        end

        private def self.print_list_help(stdout : IO) : Int32
          stdout.puts LIST_USAGE
          ExitCodes::OK
        end

        private def self.validate_list_options(parsed : ParsedArgs, options : GlobalOptions) : Nil
          unless parsed.positionals.empty? || parsed.positionals == ["list"]
            extra = parsed.positionals.reject(&.==("list")).first? || parsed.positionals.first?
            raise Error.usage("unexpected argument: #{extra}", command: "accounts.list",
              detail: "usage: sebas accounts list [options]")
          end
          if options.input
            raise Error.usage("--input is not supported by accounts list", command: "accounts.list")
          end
        end

        private def self.list_renderer : Output::TableRenderer
          ->(value : ::JSON::Any, _color : Bool) do
            entries = value["accounts"]?.try(&.as_a?) || [] of ::JSON::Any
            render_entries(entries, false)
          end
        end

        private def self.emit_fallback_list(context : Context, output_options : OutputOptions,
                                            stdout : IO) : Int32
          entries = if config = context.config
                      fallback_entries(config)
                    else
                      [] of ::JSON::Any
                    end
          payload = ::JSON::Any.new({"accounts" => ::JSON::Any.new(entries)})
          Output.write_single(payload, output_options, stdout, list_renderer, command: "accounts.list")
          entries.empty? ? 1 : 0
        end

        def self.run(args : Array(String), data_dir : Path, config_path : Path?,
                     config_dir : Path?) : Int32
          sub = args.first? || "list"
          case sub
          when "list"              then run_list(data_dir, config_path, config_dir)
          when "probe"             then run_request(data_dir, "channels.probe", {} of String => ::JSON::Any)
          when "status"            then run_status(data_dir, args[1]?)
          when "disable", "enable" then run_toggle(data_dir, sub, args[1]?)
          when "rotate-credential" then run_rotate(data_dir, args.skip(1))
          when "create"            then run_create(args, data_dir, config_path)
          when "update"            then run_fields(data_dir, "accounts.update", args[1]?, args.skip(2))
          when "delete"            then run_delete(data_dir, args[1]?)
          else
            STDERR.puts "usage: sebas accounts <list|status|probe|create|update|delete|enable|disable|rotate-credential> ..."
            1
          end
        end

        # status（M8.8-WP2 #847）：运行期快照，必须有 gateway（无运行时无真值，
        # 不伪造空状态——§4.1 口径）。
        private def self.run_status(data_dir : Path, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts status <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.status", payload)
        end

        # status 渲染：单账号面板行（list 渲染器处理的是 accounts[] 数组，不共用）。
        def self.render_status(payload : ::JSON::Any) : String
          hash = payload.as_h
          lines = ["#{hash["channel"]?}/#{hash["account_id"]?}\t#{hash["health"]?}\tbound=#{hash["bound"]?}"]
          # null 段（未绑定无 token/限流、无失败无 last_error）跳过：as_h? 过滤 null。
          if token = hash["token"]?.try(&.as_h?)
            expires = token["expires_at"]?.try(&.as_s?) || "-"
            lines << "token: #{token["state"]?} (expires #{expires})"
          end
          if rate = hash["rate_limit"]?.try(&.as_h?)
            buckets = rate["buckets"]?.try(&.as_a?.try(&.size)) || 0
            lines << "rate_limit: rate=#{rate["rate"]?} burst=#{rate["burst"]?} buckets=#{buckets}"
          end
          if error = hash["last_error"]?.try(&.as_h?)
            lines << "last_error: #{error["at"]?} #{error["operation"]?} #{error["message"]?}"
          end
          lines << "last_success_at: #{hash["last_success_at"]? || "-"}"
          lines << "last_event_at: #{hash["last_event_at"]? || "-"}"
          lines.join('\n')
        end

        # "channel/account" → {channel, account}；格式不对返回 nil（typed error 在调用方）。
        def self.split_target(target : String?) : {String, String}?
          return if target.nil?
          parts = target.split('/', 2)
          return unless parts.size == 2
          return if parts[0].empty? || parts[1].empty?
          {parts[0], parts[1]}
        end

        # 列表渲染（list/probe 共用；spec 直接测这个纯函数）。
        def self.render_entries(entries : Array(::JSON::Any), probe : Bool) : String
          lines = entries.map do |entry|
            hash = entry.as_h
            channel = hash["channel"]?.try(&.as_s?) || "?"
            account = hash["account_id"]?.try(&.as_s?) || "?"
            health = hash["health"]?.try(&.as_s?) || "unknown"
            last = hash["last_event_at"]?.try(&.as_s?) || "-"
            error = hash["error"]?.try(&.as_s?)
            status = if error
                       "error: #{error}"
                     elsif probe
                       "ok"
                     else
                       hash["bound"]?.try(&.as_bool?) ? "bound" : "unbound"
                     end
            "#{channel}/#{account}\t#{status}\t#{health}\t#{last}"
          end
          lines.join('\n')
        end

        private def self.discovery_path(data_dir : Path) : Path
          data_dir / "ipc" / "discovery.json"
        end

        private def self.run_list(data_dir : Path, config_path : Path?, config_dir : Path?) : Int32
          path = discovery_path(data_dir)
          if File.exists?(path)
            return run_request(data_dir, "accounts.list", {} of String => ::JSON::Any)
          end
          fallback_list(config_path, config_dir)
        end

        # 无 gateway：按配置列出（四渠道），状态标 gateway-offline。
        private def self.fallback_list(config_path : Path?, config_dir : Path?) : Int32
          config = ::Sebas::Platform::Config::Loader.load(config_path || Path[""], config_dir: config_dir)
          entries = fallback_entries(config)
          puts render_entries(entries, false)
          entries.empty? ? 1 : 0
        rescue ex : ::Sebas::Platform::Config::ConfigError
          STDERR.puts "config rejected: #{ex.message}"
          1
        end

        private def self.fallback_entries(config : ::Sebas::Platform::Config::Config) : Array(::JSON::Any)
          entries = [] of ::JSON::Any
          {
            "email" => config.channels.email,
            "wecom" => config.channels.wecom,
            "lark"  => config.channels.lark,
            "slack" => config.channels.slack,
          }.each do |channel, section|
            section.try(&.accounts.each do |account|
              entries << ::JSON::Any.new({
                "channel"       => ::JSON::Any.new(channel),
                "account_id"    => ::JSON::Any.new(account.id),
                "bound"         => ::JSON::Any.new(false),
                "health"        => ::JSON::Any.new("gateway-offline"),
                "last_event_at" => ::JSON::Any.new(nil.as(String?)),
                "error"         => ::JSON::Any.new(nil.as(String?)),
              })
            end)
          end
          entries
        end

        private def self.run_toggle(data_dir : Path, sub : String, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts #{sub} <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.#{sub}", payload)
        end

        # create 分流（M8.8-WP4 #849）：`--qr` 走本地 onboarding 落地（Landing，
        # 不经 gateway），其余仍走 IPC accounts.create（Q4：不接凭据）。
        private def self.run_create(args : Array(String), data_dir : Path,
                                    config_path : Path?) : Int32
          if args.includes?("--qr")
            return ::Sebas::Platform::Onboarding::AccountsQr.run(args.skip(1), data_dir, config_path)
          end
          run_fields(data_dir, "accounts.create", args[1]?, args.skip(2))
        end

        # rotate-credential（M8.8-WP3 #848，契约 §4.3）：只收来源不收明文——
        # 位置参数 secret 已随 source-only 移除（v0.6.0 未发布，无兼容分支）。
        # `--source file:<path>|env:<NAME>` 原样声明给 gateway 就地读取；
        # `--source stdin` 由 CLI 在本机读 stdin，值经 IPC 可信通道
        # （stdin_value 字段）交给 gateway，不进参数列表与回执。
        private def self.run_rotate(data_dir : Path, args : Array(String)) : Int32
          usage = "accounts rotate-credential <channel>/<account> <name> --source file:<path>|env:<NAME>|stdin"
          pair = split_target(args[0]?)
          name = args[1]?
          return usage_error(usage) unless pair && name
          spec, parse_error = parse_rotate_source(args.skip(2))
          return usage_error("#{usage} (#{parse_error})") if parse_error
          return usage_error(usage) if spec.nil? || spec.empty?

          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
            "name"       => ::JSON::Any.new(name),
          } of String => ::JSON::Any
          failure = apply_rotate_source(payload, spec, usage)
          return failure if failure
          run_request(data_dir, "accounts.rotate-credential", payload)
        end

        # 把 --source 声明写进 payload（file/env 原样声明，stdin 本机读值走
        # stdin_value）；失败返回退出码，成功返回 nil。
        private def self.apply_rotate_source(payload : Hash(String, ::JSON::Any),
                                             spec : String, usage : String) : Int32?
          kind, _, detail = spec.partition(":")
          case kind
          when "file"
            return usage_error("#{usage} (file source needs a path)") if detail.empty?
            payload["source"] = ::JSON.parse(%({"kind":"file","path":#{detail.to_json}}))
          when "env"
            return usage_error("#{usage} (env source needs a name)") if detail.empty?
            payload["source"] = ::JSON.parse(%({"kind":"env","name":#{detail.to_json}}))
          when "stdin"
            value = STDIN.gets(chomp: true)
            if value.nil? || value.empty?
              STDERR.puts "error: no value on stdin"
              return 1
            end
            payload["source"] = ::JSON.parse(%({"kind":"stdin"}))
            payload["stdin_value"] = ::JSON::Any.new(value)
          else
            return usage_error("accounts rotate-credential unknown --source '#{spec}' (file:<path>|env:<NAME>|stdin)")
          end
          nil
        end

        # 解析 --source 声明；返回 {spec, error}，error 非空即用法错误文本。
        # 旧位置参数 secret 一律拒绝：值不进 CLI 参数列表（§4.3）。
        private def self.parse_rotate_source(rest : Array(String)) : {String?, String?}
          spec : String? = nil
          i = 0
          while i < rest.size
            arg = rest[i]
            if arg.starts_with?("--source=")
              return {nil, "duplicate --source"} unless spec.nil?
              spec = arg.sub("--source=", "")
            elsif arg == "--source"
              return {nil, "missing value after --source"} if i + 1 >= rest.size
              return {nil, "duplicate --source"} unless spec.nil?
              i += 1
              spec = rest[i]
            elsif arg.starts_with?("-")
              return {nil, "unknown flag '#{arg}'"}
            else
              return {nil, "secrets are not accepted as arguments; use --source"}
            end
            i += 1
          end
          {spec, nil}
        end

        # create / update：`<channel>/<account> key=value ...`；值一律按字符串
        # 传（端口等整数字段走 HTTP 或后续 JSON 支持），凭据字段服务层拒绝。
        private def self.run_fields(data_dir : Path, command : String, target : String?,
                                    pairs : Array(String)) : Int32
          pair = split_target(target)
          usage = "accounts #{command.sub("accounts.", "")} <channel>/<account> [key=value ...]"
          return usage_error(usage) unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          } of String => ::JSON::Any
          pairs.each do |pair_text|
            key, value = pair_text.split('=', 2)
            return usage_error("#{usage} (bad pair '#{pair_text}')") if key.nil? || key.empty? || value.nil?
            payload[key] = ::JSON::Any.new(value)
          end
          run_request(data_dir, command, payload)
        end

        private def self.run_delete(data_dir : Path, target : String?) : Int32
          pair = split_target(target)
          return usage_error("accounts delete <channel>/<account>") unless pair
          payload = {
            "channel"    => ::JSON::Any.new(pair[0]),
            "account_id" => ::JSON::Any.new(pair[1]),
          }
          run_request(data_dir, "accounts.delete", payload)
        end

        private def self.run_request(data_dir : Path, command : String,
                                     payload : Hash(String, ::JSON::Any)) : Int32
          path = discovery_path(data_dir)
          unless File.exists?(path)
            STDERR.puts "gateway not running: #{path} missing; start `sebas gateway` first"
            return 1
          end
          client = ::Sebas::Admin::TUI::Client.new(path)
          begin
            ack = client.handshake
            unless ack
              STDERR.puts "gateway handshake failed (protocol mismatch?)"
              return 1
            end
            response = client.request(command, payload)
            return handshake_error(command) unless response
            unless response["ok"]?.try(&.as_bool?)
              STDERR.puts "error: #{response["error"]?.try(&.as_s?) || "unknown"}"
              return 1
            end
            body = response["payload"]?.try(&.as_h?) || {} of String => ::JSON::Any
            if accounts = body["accounts"]?
              puts render_entries(accounts.as_a, command == "channels.probe")
            elsif command == "accounts.status"
              # 单账号面板：payload 即 status 对象本身
              puts render_status(::JSON::Any.new(body))
            else
              puts "ok"
            end
            0
          rescue ex : ::Exception
            STDERR.puts "gateway request failed: #{ex.message}"
            1
          ensure
            client.close
          end
        end

        private def self.handshake_error(command : String) : Int32
          STDERR.puts "no response for #{command} (gateway closed or timeout)"
          1
        end

        private def self.usage_error(text : String) : Int32
          STDERR.puts "usage: sebas #{text}"
          1
        end
      end
    end
  end
end
