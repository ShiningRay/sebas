require "json"
require "./cli_args"
require "./cli_help"
require "./cli_output"
require "./cli_ipc"

# `sebas ipc <command> [--input <path|->] [--param key=value ...]` 逃生门
# （M12.5-WP1 #1055；Proposal §3.6/§3.7）。直接构造/发送 IPC 帧并经既有
# TUI::Client 握手认证；写命令仍由服务端认证闸拒绝/放行，不绕过认证。
module Sebas
  module Platform
    module CLI
      module IpcCommand
        PARAM_FLAG = FlagSpec.new("--param", [] of String, true, true,
          "Add/override an IPC frame field (key=value; repeatable)", "KEY=VALUE")
        FLAGS = Args.flags([PARAM_FLAG])

        def self.help_text : String
          entry = CommandCatalog.entry("ipc")
          body = entry ? entry.help_text : "usage: sebas ipc <command> [options]"
          body + "\n\nExit codes: 0 ok | 1 IPC error | 2 usage/jq missing | 3 connection/handshake | " \
                 "4 auth | 5 explicitly registered not-found | 6 timeout"
        end

        # ameba:disable Metrics/CyclomaticComplexity — 逃生门参数/输入/输出一次性校验与分派
        def self.run(args : Array(String), stdin : IO, stdout : IO, stderr : IO,
                     global_config : String? = nil) : Int32
          ipc_command : String? = nil
          begin
            parsed = ArgParser.new(FLAGS, "ipc").parse(args)
            options = Args.global_options(parsed, "ipc")
            if options.help?
              stdout.puts help_text
              return ExitCodes::OK
            end
            positionals = parsed.positionals
            if positionals.empty?
              raise Error.usage("missing IPC command", command: "ipc",
                detail: "usage: sebas ipc <command> [--input <path|->] [--param key=value ...]")
            end
            if positionals.size > 1
              raise Error.usage("unexpected argument: #{positionals[1]}", command: "ipc",
                detail: "usage: sebas ipc <command> [options]")
            end
            ipc_command = positionals.first
            if ipc_command.strip.empty?
              raise Error.usage("missing IPC command", command: "ipc")
            end
            if ipc_command == "help"
              stdout.puts help_text
              return ExitCodes::OK
            end

            named = parse_params(parsed.values_of("--param"), ipc_command)
            input = if path = options.input
                      Input.read_json_object(path, stdin, command: ipc_command)
                    else
                      {} of String => JSON::Any
                    end
            payload = Input.merge(input, named, command: ipc_command, named_label: "--param")
            if payload.has_key?("type")
              raise Error.usage("reserved frame field 'type' cannot be supplied via --input/--param",
                command: ipc_command)
            end
            if id_value = payload["id"]?
              unless id_value.as_s?
                raise Error.usage("frame field 'id' must be a string", command: ipc_command)
              end
            end
            if options.jq
              Jq.ensure_available!(ipc_command)
            end

            context = Context.resolve(explicit_config: options.config || global_config)
            output_options = OutputOptions.from(options, stdout.tty?, context.no_color?)
            transport = Transport.new(context, options.timeout, options.verbose?, stderr, command: ipc_command)
            begin
              response_payload = transport.request(ipc_command, payload)
              Output.write_single(response_payload, output_options, stdout, command: ipc_command)
              ExitCodes::OK
            rescue ex : Error
              ex.command = ipc_command if ex.command.empty?
              ex.write(stderr)
              ex.exit_code
            ensure
              transport.close
            end
          rescue ex : Error
            ex.command = ipc_command || "ipc" if ex.command.empty?
            ex.write(stderr)
            ex.exit_code
          rescue ex : ::Exception
            err = Error.ipc("command failed", command: ipc_command || "ipc", detail: ex.message.to_s)
            err.write(stderr)
            err.exit_code
          end
        end

        private def self.parse_params(raw_values : Array(String), command : String) : Hash(String, JSON::Any)
          named = {} of String => JSON::Any
          raw_values.each do |raw|
            eq = raw.index('=')
            unless eq && eq > 0
              raise Error.usage("invalid --param value: #{raw}", command: command, detail: "expected key=value")
            end
            key = raw[0...eq]
            value = raw[(eq + 1)..]
            if named.has_key?(key)
              raise Error.usage("duplicate --param field: #{key}", command: command)
            end
            named[key] = JSON::Any.new(value)
          end
          named
        end
      end
    end
  end
end
