require "json"
require "socket"
require "./cli_args"
require "./cli_context"
require "./cli_errors"
require "./cli_output"
require "../../admin/ipc/protocol"
require "../../admin/tui/client"

# sebas doctor 客户端自检（M12.5-WP5 #1059；契约 sebas-cli-agent-facing.md
# §4.3/§6.2，WBS §6 E11）。纯客户端检查，不经 IPC 命令面：
# 1. config/paths——与 gateway 同一套 PathContext/Loader（config 可读、
#    discovery 路径与 token 覆盖解析，含 .env 装载）；
# 2. discovery——文件可读、JSON 对象、protocol/version 与 IPC::PROTOCOL/
#    VERSION 一致；
# 3. token——SEBAS_TOKEN 或 discovery 内 token 存在且非空白；只报存在与否
#    与来源，不回显值；
# 4. gateway——discovery host/port TCP 可达（非 tcp transport 记 skipped）；
# 5. handshake——TUI::Client 握手（hello/hello_ack，协议不符视为失败）。
# 结果走 WP1 输出层（isatty 表格 / --json / --jq / --pretty）；退出码：0 全
# 过、2 参数错误、3 路径/discovery/可达性/握手失败、4 token 缺失（1/6 保留
# 给内部错误与超时语义）。首个失败检查之后的项记 skipped；检查失败不得报 0。
# 不访问 discovery 之外的任何网络服务，不读写秘密值。
module Sebas
  module Platform
    module CLI
      module DoctorCommand
        extend self

        record Check, name : String, ok : Bool, skipped : Bool, detail : String,
          exit_code : Int32 do
          def to_payload : JSON::Any
            JSON::Any.new({
              "name"    => JSON::Any.new(name),
              "ok"      => JSON::Any.new(ok),
              "skipped" => JSON::Any.new(skipped),
              "detail"  => JSON::Any.new(detail),
            } of String => JSON::Any)
          end
        end

        def run(args : Array(String), global_config : String?, stdin : IO, stdout : IO,
                stderr : IO) : Int32
          parsed = ArgParser.new(Args.flags, "doctor").parse(args)
          options = Args.global_options(parsed, "doctor")
          if options.help?
            stdout.puts(CommandCatalog.help_text(["doctor"]) || "usage: sebas doctor [options]")
            return 0
          end
          context, checks, fail_code = run_checks(options, global_config)
          payload_checks = checks.map(&.to_payload)
          all_ok = checks.all?(&.ok)
          payload = JSON::Any.new({
            "ok"     => JSON::Any.new(all_ok),
            "checks" => JSON::Any.new(payload_checks),
          } of String => JSON::Any)
          output_options = OutputOptions.from(options, stdout.tty?, context.try(&.no_color?) || false)
          Output.write_single(payload, output_options, stdout, command: "doctor")
          fail_code
        rescue ex : Error
          ex.write(stderr)
          ex.exit_code
        end

        # 依序执行检查；首个失败后其余记 skipped（不改变失败退出码）。
        # config/paths 检查：与 gateway 同一套 Context.resolve（含 .env/discovery
        # 覆盖解析）；失败记 check 并返回 nil。
        private def resolve_context(options : GlobalOptions, global_config : String?,
                                    checks : Array(Check)) : Context?
          context = Context.resolve(explicit_config: options.config || global_config)
          checks << Check.new("config", true, false,
            "config readable (#{context.config_path})", 0)
          context
        rescue ex : Error
          checks << Check.new("config", false, false, ex.error, ex.exit_code)
          nil
        end

        private def run_checks(options : GlobalOptions, global_config : String?) : Tuple(Context?, Array(Check), Int32)
          checks = [] of Check
          resolved = resolve_context(options, global_config, checks)
          return nil, append_skips(checks, %w[discovery token gateway handshake], "config check failed"), first_fail(checks) unless resolved
          ctx = resolved

          node = read_discovery(ctx.discovery_path)
          if node.nil?
            checks << Check.new("discovery", false, false,
              "discovery unreadable or not a JSON object (#{ctx.discovery_path})", ExitCodes::CONNECTION)
            return resolved, append_skips(checks, %w[token gateway handshake], "discovery check failed"), first_fail(checks)
          end
          if discovery_protocol_mismatch?(node)
            checks << Check.new("discovery", false, false,
              "protocol/version mismatch (need #{::Sebas::Admin::IPC::PROTOCOL} v#{::Sebas::Admin::IPC::VERSION})",
              ExitCodes::CONNECTION)
            return resolved, append_skips(checks, %w[token gateway handshake], "discovery check failed"), first_fail(checks)
          end
          checks << Check.new("discovery", true, false,
            "protocol #{::Sebas::Admin::IPC::PROTOCOL} v#{::Sebas::Admin::IPC::VERSION}", 0)

          token, source = resolve_token(ctx, node)
          if token
            checks << Check.new("token", true, false, "token present (source: #{source})", 0)
          else
            checks << Check.new("token", false, false, "token missing", ExitCodes::AUTH)
            return resolved, append_skips(checks, %w[gateway handshake], "token missing"), first_fail(checks)
          end

          checks << gateway_check(node)
          return resolved, append_skips(checks, %w[handshake], "gateway unreachable"), first_fail(checks) unless checks.last.ok

          checks << handshake_check(ctx, options.timeout, token)
          {resolved, checks, first_fail(checks)}
        end

        private def read_discovery(path : Path) : Hash(String, JSON::Any)?
          return unless File.exists?(path)
          JSON.parse(File.read(path)).as_h?
        rescue JSON::ParseException
          nil
        end

        private def discovery_protocol_mismatch?(node : Hash(String, JSON::Any)) : Bool
          protocol = node["protocol"]?.try(&.as_s?)
          version = node["version"]?.try(&.as_i?)
          (protocol && protocol != ::Sebas::Admin::IPC::PROTOCOL) ||
            (version && version != ::Sebas::Admin::IPC::VERSION) ||
            protocol.nil? || version.nil?
        end

        # 只判存在与非空白；来源记 env（SEBAS_TOKEN）/discovery，不回显值。
        private def resolve_token(context : Context, node : Hash(String, JSON::Any)) : Tuple(String?, String)
          if override = context.token_override
            return (override.strip.empty? ? nil : override), "env"
          end
          from_file = node["token"]?.try(&.as_s?)
          if from_file && !from_file.strip.empty?
            return from_file, "discovery"
          end
          {nil, "missing"}
        end

        private def gateway_check(node : Hash(String, JSON::Any)) : Check
          transport = node["transport"]?.try(&.as_s?) || "tcp"
          unless transport == "tcp"
            return Check.new("gateway", true, true, "skipped: transport #{transport}", 0)
          end
          host = node["host"]?.try(&.as_s?)
          port = node["port"]?.try(&.as_i?)
          return Check.new("gateway", false, false, "discovery missing host/port",
            ExitCodes::CONNECTION) unless host && port
          begin
            socket = TCPSocket.new(host, port, connect_timeout: 2.seconds)
            socket.close
            Check.new("gateway", true, false, "tcp reachable #{host}:#{port}", 0)
          rescue ex : ::Exception
            Check.new("gateway", false, false, "tcp connect failed (#{ex.class})", ExitCodes::CONNECTION)
          end
        end

        private def handshake_check(context : Context, timeout : Time::Span, token : String) : Check
          client = ::Sebas::Admin::TUI::Client.new(context.discovery_path, timeout, token: token,
            connect_timeout: timeout)
          ack = client.handshake
          client.close
          return Check.new("handshake", true, false, "hello_ack ok", 0) if ack
          Check.new("handshake", false, false,
            "handshake failed (closed, protocol mismatch, or timeout)", ExitCodes::CONNECTION)
        rescue ex : ::Exception
          Check.new("handshake", false, false, "gateway connect failed (#{ex.class})", ExitCodes::CONNECTION)
        end

        private def append_skips(checks : Array(Check), names : Array(String), reason : String) : Array(Check)
          names.each do |name|
            next if checks.any? { |check| check.name == name }
            checks << Check.new(name, false, true, "skipped: #{reason}", 0)
          end
          checks
        end

        private def first_fail(checks : Array(Check)) : Int32
          failed = checks.find { |check| !check.ok && !check.skipped }
          failed ? failed.exit_code : ExitCodes::OK
        end

        CommandCatalog.register(HelpEntry.new(
          "doctor",
          "Client-side self check: config/discovery/token presence/gateway reachability/handshake.",
          "sebas doctor [options]",
          options: [
            "--json | --pretty      Force JSON or table output; --jq <filter> filters JSON",
            "--config, -c <path>    Config file path (global --config also accepted)",
            "--timeout <seconds>    Handshake/connect timeout (default 30; supports ms/s suffix)",
            "--verbose              Verbose global flag (reserved; doctor prints check report only)",
            "Exit codes             0 all pass, 2 usage, 3 config/discovery/reachability/handshake, 4 token missing; failed check never exits 0",
            "Secrets                token presence is reported, never its value",
          ]
        ))
        CommandCatalog.register_handler(
          "doctor",
          ->(args : Array(String), global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32 do
            DoctorCommand.run(args, global_config, stdin, stdout, stderr)
          end,
        )
      end
    end
  end
end
