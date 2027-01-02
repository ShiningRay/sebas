require "json"
require "log"
require "../config/paths"
require "../config/loader"
require "../update/codes"
require "../update/state_store"
require "../update/managed_root"
require "../update/status_projection"
require "../update/checker"
require "../update/stager"
require "../../admin/tui/client"

module Sebas
  module Platform
    module CLI
      # `sebas update status|check|apply`（self-update.md §9，M13-WP4 #1144）：
      # status 只读本地投影（不联网）；check 拉取验签清单比较版本（不下载资产、不落盘）；
      # apply 复用 WP2 暂存并在受监督 gateway 可及时经认证 IPC 请求排空，否则报告 staged。
      # 退出码：0 成功/已最新；1 拒绝或不可用；2 用法错误；3 需人工处理。
      module UpdateCommand
        extend self
        Log = ::Sebas::Log.for("cli")

        EXIT_OK    = 0
        EXIT_ERROR = 1
        EXIT_USAGE = 2
        EXIT_HUMAN = 3

        USAGE = <<-TEXT
          usage: sebas update status [--json] [--config PATH]
                 sebas update check [--json] [--config PATH]
                 sebas update apply [--json] [--config PATH]
          TEXT

        def run(args : Array(String), global_config : String? = nil,
                stdout : IO = STDOUT, stderr : IO = STDERR) : Int32
          sub = args.first?
          if sub.nil?
            stderr.puts USAGE
            return EXIT_USAGE
          end
          if sub == "--help" || sub == "-h"
            stdout.puts USAGE
            return EXIT_OK
          end
          unless {"status", "check", "apply"}.includes?(sub)
            stderr.puts "unknown update subcommand #{sub.inspect}"
            stderr.puts USAGE
            return EXIT_USAGE
          end
          json = false
          explicit_config = global_config
          index = 1
          while index < args.size
            arg = args[index]
            case arg
            when "--json"
              json = true
              index += 1
            when "--config", "-c"
              value = args[index + 1]?
              if value.nil? || value.empty?
                stderr.puts "option #{arg} requires a value"
                return EXIT_USAGE
              end
              explicit_config = value
              index += 2
            else
              stderr.puts "unsupported argument #{arg.inspect}"
              return EXIT_USAGE
            end
          end
          case sub
          when "status" then run_status(explicit_config, json, stdout)
          when "check"  then run_check(explicit_config, json, stdout)
          else               run_apply(explicit_config, json, stdout)
          end
        end

        private def resolve_ctx(explicit_config : String?) : Config::PathContext
          Config::PathContext.resolve(explicit_config, cwd: Path[Dir.current], env_file: nil)
        end

        private def resolve_root(ctx : Config::PathContext) : Path
          root = Update::ManagedRoot.resolve(nil, ctx.home)
          Update::ManagedRoot.load_marker(root)
          root
        end

        private def load_config(ctx : Config::PathContext) : Config::Config?
          return unless File.exists?(ctx.config_path)
          Config::Loader.load(ctx.config_path, config_dir: ctx.config_dir)
        rescue ex : Config::ConfigError
          Log.warn { "update config load failed: #{ex.message}" }
          nil
        end

        private def exit_for_code(code : String) : Int32
          case code
          when Update::RejectionCode::STATE_CORRUPT, "blocked_schema_incompatible"
            EXIT_HUMAN
          else
            EXIT_ERROR
          end
        end

        private def emit_error(stdout : IO, json : Bool, code : String, message : String) : Nil
          if json
            stdout.puts({"ok" => false, "code" => code, "error" => message}.to_json)
          else
            stdout.puts "error (#{code}): #{message}"
          end
        end

        private def run_status(explicit_config : String?, json : Bool, stdout : IO) : Int32
          ctx = resolve_ctx(explicit_config)
          root = resolve_root(ctx)
          payload = Update::StatusProjection.project(root)
          if json
            stdout.puts payload.to_json
          else
            print_status_text(stdout, payload)
          end
          EXIT_OK
        rescue ex : Update::UpdateError
          emit_error(stdout, json, ex.code, ex.message.to_s)
          exit_for_code(ex.code)
        rescue ex : Config::ConfigError
          emit_error(stdout, json, "config_error", ex.message.to_s)
          EXIT_ERROR
        end

        private def print_status_text(stdout : IO, payload : Hash(String, JSON::Any)) : Nil
          stdout.puts "managed_root: #{payload["managed_root"].as_s}"
          if cur = payload["current"].as_h?
            stdout.puts "current: #{cur["version"].as_s} (platform #{cur["platform"].as_s}, " \
                        "db_target_schema #{cur["db_target_schema"].as_i}, confirmed_at #{cur["confirmed_at"].as_s})"
          else
            stdout.puts "current: none"
          end
          if p = payload["pending"].as_h?
            err = p["error"]?.try(&.as_s?)
            stdout.puts "pending: #{p["phase"].as_s} #{p["target_version"].as_s} " \
                        "(attempts #{p["attempts"].as_i}/#{p["max_attempts"].as_i})#{err ? " error=#{err}" : ""}"
          else
            stdout.puts "pending: none"
          end
          if lc = payload["last_check"].as_h?
            stdout.puts "last_check: #{lc["checked_at"].as_s} latest=#{lc["latest_version"].as_s} " \
                        "available=#{lc["available"].as_bool} channel=#{lc["channel"].as_s}"
          else
            stdout.puts "last_check: none"
          end
        end

        private def run_check(explicit_config : String?, json : Bool, stdout : IO) : Int32
          ctx = resolve_ctx(explicit_config)
          root = resolve_root(ctx)
          current = Update::StateStore.read_current(root) ||
                    raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                      "updates/current.json missing; cannot check update")
          channel = load_config(ctx).try(&.update).try(&.channel) || "stable"
          outcome = Update::Checker.new.check(current.version, channel)
          if json
            stdout.puts({
              "ok"              => true,
              "current_version" => outcome.current_version,
              "latest_version"  => outcome.latest_version,
              "channel"         => outcome.channel,
              "available"       => outcome.available,
            }.to_json)
          elsif outcome.available
            stdout.puts "update available: #{outcome.current_version} -> #{outcome.latest_version} (#{outcome.channel})"
          else
            stdout.puts "up to date: #{outcome.current_version} (#{outcome.channel})"
          end
          EXIT_OK
        rescue ex : Update::UpdateError
          emit_error(stdout, json, ex.code, ex.message.to_s)
          exit_for_code(ex.code)
        rescue ex : Config::ConfigError
          emit_error(stdout, json, "config_error", ex.message.to_s)
          EXIT_ERROR
        end

        private def run_apply(explicit_config : String?, json : Bool, stdout : IO) : Int32
          ctx = resolve_ctx(explicit_config)
          root = resolve_root(ctx)
          current = Update::StateStore.read_current(root) ||
                    raise Update::UpdateError.new(Update::RejectionCode::STATE_CORRUPT,
                      "updates/current.json missing; cannot apply update")
          return EXIT_HUMAN if reject_blocked_pending(stdout, json, root)
          config = load_config(ctx)
          channel, allow_major, allow_prerelease = apply_flags(config)
          applier = Update::Applier.new(Update::Stager.new(root: root, channel: channel),
            -> { request_drain(ctx, config) == "draining" })
          outcome = applier.apply(allow_major: allow_major, allow_prerelease: allow_prerelease)
          print_apply_outcome(stdout, json, outcome, current.version)
          EXIT_OK
        rescue ex : Update::UpdateError
          emit_error(stdout, json, ex.code, ex.message.to_s)
          exit_for_code(ex.code)
        rescue ex : Config::ConfigError
          emit_error(stdout, json, "config_error", ex.message.to_s)
          EXIT_ERROR
        end

        private def reject_blocked_pending(stdout : IO, json : Bool, root : Path) : Bool
          pending = Update::StateStore.read_pending(root)
          return false unless pending && pending.phase == "blocked_schema_incompatible"
          emit_error(stdout, json, "blocked_schema_incompatible",
            "pending update is blocked (schema incompatible); manual recovery required")
          true
        end

        private def apply_flags(config : Config::Config?) : {String, Bool, Bool}
          update = config.try(&.update)
          {update.try(&.channel) || "stable",
           update.try(&.allow_major?) || false,
           update.try(&.allow_prerelease?) || false}
        end

        private def print_apply_outcome(stdout : IO, json : Bool,
                                        outcome : Update::Applier::Outcome, current_version : String) : Nil
          if outcome.status.up_to_date?
            if json
              stdout.puts({"ok" => true, "status" => "up_to_date", "current_version" => current_version}.to_json)
            else
              stdout.puts "up to date: #{current_version}"
            end
            return
          end
          status = outcome.status.draining? ? "draining" : "staged"
          target = outcome.target_version || ""
          if json
            stdout.puts({"ok" => true, "status" => status, "target_version" => target,
                         "current_version" => current_version}.to_json)
          else
            stdout.puts "update #{status}: #{current_version} -> #{target}"
          end
        end

        # 受监督 gateway 可及时经认证 IPC 请求排空（复用 WP3 同一控制命令）；不可达或
        # 未受监督一律报告 staged（下次监督器启动生效）。
        private def request_drain(ctx : Config::PathContext, config : Config::Config?) : String
          return "staged" unless config
          data_dir = ctx.with_data_dir(config.gateway.data_dir).data_dir
          discovery = data_dir / "ipc" / "discovery.json"
          return "staged" unless File.file?(discovery)
          client = ::Sebas::Admin::TUI::Client.new(discovery, read_timeout: 5.seconds, connect_timeout: 2.seconds)
          begin
            return "staged" unless client.handshake
            resp = client.request("update.drain_for_update", {} of String => JSON::Any, "update-apply")
            return "staged" unless resp
            resp["ok"]?.try(&.as_bool?) ? "draining" : "staged"
          ensure
            client.close
          end
        rescue ex
          Log.warn { "drain request unavailable (#{ex.class.name}); update remains staged" }
          "staged"
        end
      end
    end
  end
end
