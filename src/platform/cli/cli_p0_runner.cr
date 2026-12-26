# frozen_string_literal: true

require "set"
require "./cli_p0_model"
require "./cli_args"
require "./cli_errors"
require "./cli_output"
require "./cli_ipc"
require "./cli_help"

# P0 命令统一执行器（M12.5-WP2 #1056）：子命令解析、flag→payload、--input
# 冲突/必填校验、真实 IPC 请求与双模输出。不实现业务语义、不改认证口径。
module Sebas
  module Platform
    module CLI
      module P0Runner
        extend self

        COMMON_NAMES = Args::COMMON_FLAGS.map(&.name).to_set

        def run_group(group : String, commands : Array(P0Command), args : Array(String),
                      global_config : String?, stdin : IO, stdout : IO, stderr : IO) : Int32
          parsed = parse_args(group, commands, args)
          selected = find_command(commands, parsed.positionals)
          unless selected
            if parsed.flag?("--help")
              stdout.puts(group_help(group, commands))
              return ExitCodes::OK
            end
            raise subcommand_error(group, commands, parsed.positionals)
          end
          command, consumed = selected
          options = Args.global_options(parsed, command.ipc)
          if options.help?
            stdout.puts(CommandCatalog.help_text([group] + command.words) || group_help(group, commands))
            return ExitCodes::OK
          end
          named = build_named(command, parsed, consumed)
          payload = merged_payload(command, named, options, stdin)
          validate_payload(command, payload)
          execute(command, payload, options, global_config, stdout, stderr)
        rescue ex : Error
          ex.command = group if ex.command.empty?
          raise ex
        end

        private def parse_args(group : String, commands : Array(P0Command), args : Array(String)) : ParsedArgs
          ArgParser.new(flag_specs(commands), group).parse(args)
        rescue ex : Error
          ex.command = group if ex.command.empty?
          raise ex
        end

        private def flag_specs(commands : Array(P0Command)) : Array(FlagSpec)
          specs = Args.flags([] of FlagSpec)
          seen = Set(String).new
          commands.each do |command|
            command.flags.each do |flag|
              next if seen.includes?(flag.name)
              seen << flag.name
              specs << FlagSpec.new(flag.name, [] of String, flag.takes_value?,
                flag.repeatable?, flag.description, flag.value_name)
            end
          end
          specs
        end

        # 最长前缀匹配（sessions steer get 优于 sessions steer）。
        private def find_command(commands : Array(P0Command),
                                 positionals : Array(String)) : Tuple(P0Command, Int32)?
          best : Tuple(P0Command, Int32)? = nil
          commands.each do |command|
            next if command.words.size > positionals.size
            matched = true
            command.words.each_with_index do |word, index|
              unless positionals[index] == word
                matched = false
                break
              end
            end
            next unless matched
            if best.nil? || command.words.size > best[1]
              best = {command, command.words.size}
            end
          end
          best
        end

        private def subcommand_error(group : String, commands : Array(P0Command),
                                     positionals : Array(String)) : Error
          available = commands.map(&.words.join(" "))
          available.uniq!
          available.reject!(&.empty?)
          available.sort!
          detail = available.empty? ? "no subcommands" : "available: #{available.join(", ")}"
          if token = positionals.first?
            Error.usage("unknown #{group} subcommand: #{token}", command: group, detail: detail)
          else
            Error.usage("missing #{group} subcommand", command: group, detail: detail)
          end
        end

        private def build_named(command : P0Command, parsed : ParsedArgs,
                                consumed : Int32) : Hash(String, JSON::Any)
          named = {} of String => JSON::Any
          command.positionals.each_with_index do |positional, index|
            if raw = parsed.positionals[consumed + index]?
              add_named(named, positional.key, JSON::Any.new(raw), positional.name, command)
            end
          end

          provided = Set(String).new
          parsed.values.each_key { |key| provided << key }
          parsed.flags.each { |key| provided << key }
          provided.each do |name|
            next if COMMON_NAMES.includes?(name)
            unless command.flags.any? { |flag| flag.name == name }
              raise Error.usage("unknown option: #{name}", command: command.ipc, detail: command.usage)
            end
          end
          command.flags.each do |flag|
            present = parsed.values.has_key?(flag.name) || parsed.flag?(flag.name)
            next unless present
            add_named(named, flag.key, flag_value(flag, parsed, command.ipc), flag.name, command)
          end

          if parsed.positionals.size > consumed + command.positionals.size
            extra = parsed.positionals[consumed + command.positionals.size]
            raise Error.usage("unexpected argument: #{extra}", command: command.ipc, detail: command.usage)
          end
          named
        end

        private def flag_value(flag : P0Flag, parsed : ParsedArgs, command : String) : JSON::Any
          case flag.kind
          when :string
            JSON::Any.new(parsed.values_of(flag.name).last? || "")
          when :int
            raw = parsed.values_of(flag.name).last? || ""
            JSON::Any.new(parse_int(raw, command, flag.name))
          when :bool_value
            raw = parsed.values_of(flag.name).last? || ""
            JSON::Any.new(parse_bool(raw, command, flag.name))
          when :flag
            JSON::Any.new(true)
          when :strings
            JSON::Any.new(parsed.values_of(flag.name).map { |item| JSON::Any.new(item) })
          when :csv_strings
            items = parsed.values_of(flag.name).flat_map(&.split(','))
            items = items.map(&.strip).reject(&.empty?)
            JSON::Any.new(items.map { |item| JSON::Any.new(item) })
          else
            raise Error.usage("unsupported flag type for #{flag.name}", command: command)
          end
        end

        private def parse_int(raw : String, command : String, flag : String) : Int64
          value = raw.matches?(/\A-?\d+\z/) ? raw.to_i64? : nil
          unless value
            raise Error.usage("option #{flag} requires an integer", command: command, detail: raw)
          end
          value
        end

        private def parse_bool(raw : String, command : String, flag : String) : Bool
          case raw.downcase
          when "true", "1"  then true
          when "false", "0" then false
          else
            raise Error.usage("option #{flag} requires true or false", command: command, detail: raw)
          end
        end

        private def add_named(named : Hash(String, JSON::Any), key : String, value : JSON::Any,
                              source : String, command : P0Command) : Nil
          if named.has_key?(key)
            raise Error.usage("conflicting field: #{key}", command: command.ipc,
              detail: "#{source} duplicates another argument")
          end
          named[key] = value
        end

        private def merged_payload(command : P0Command, named : Hash(String, JSON::Any),
                                   options : GlobalOptions, stdin : IO) : Hash(String, JSON::Any)
          input = if path = options.input
                    Input.read_json_object(path, stdin, command: command.ipc)
                  else
                    {} of String => JSON::Any
                  end
          Input.merge(input, named, command: command.ipc, named_label: "named arguments")
        end

        private def validate_payload(command : P0Command, payload : Hash(String, JSON::Any)) : Nil
          if payload.has_key?("type")
            raise Error.usage("reserved frame field 'type' cannot be supplied via --input", command: command.ipc)
          end
          if id_value = payload["id"]?
            unless id_value.as_s?
              raise Error.usage("frame field 'id' must be a string", command: command.ipc)
            end
          end
          command.required_keys.each do |key|
            next if payload.has_key?(key)
            label = required_label(command, key)
            raise Error.usage("missing required argument: #{label}", command: command.ipc, detail: command.usage)
          end
        end

        private def required_label(command : P0Command, key : String) : String
          if positional = command.positionals.find { |item| item.key == key }
            return positional.name
          end
          if flag = command.flags.find { |item| item.key == key }
            return flag.name
          end
          key
        end

        private def group_help(group : String, commands : Array(P0Command)) : String
          CommandCatalog.help_text([group]) ||
            "usage: sebas #{group} [options]\n\n#{commands.map(&.usage).join("\n")}"
        end

        private def execute(command : P0Command, payload : Hash(String, JSON::Any),
                            options : GlobalOptions, global_config : String?,
                            stdout : IO, stderr : IO) : Int32
          Jq.ensure_available!(command.ipc) if options.jq
          context = Context.resolve(explicit_config: options.config || global_config)
          output_options = OutputOptions.from(options, stdout.tty?, context.no_color?)
          transport = Transport.new(context, options.timeout, options.verbose?, stderr, command: command.ipc)
          begin
            response = transport.request(command.ipc, payload)
            Output.write_single(response, output_options, stdout, command: command.ipc)
            ExitCodes::OK
          ensure
            transport.close
          end
        rescue ex : Error
          ex.command = command.ipc if ex.command.empty?
          raise ex
        end
      end
    end
  end
end
