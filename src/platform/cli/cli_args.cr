require "json"
require "./cli_errors"

# CLI 参数层（M12.5-WP1 #1055）：公共 flag、--input 优先级/冲突与 --timeout。
# WP2–WP5 复用 ArgParser/ParsedArgs/GlobalOptions/Input，不各自重写解析。
module Sebas
  module Platform
    module CLI
      class FlagSpec
        getter name : String
        getter aliases : Array(String)
        getter? takes_value : Bool
        getter? repeatable : Bool
        getter description : String
        getter value_name : String

        def initialize(@name : String, @aliases : Array(String) = [] of String,
                       @takes_value : Bool = false, @repeatable : Bool = false,
                       @description : String = "", @value_name : String = "VALUE")
        end

        def matches?(token : String) : Bool
          token == @name || @aliases.includes?(token)
        end
      end

      class ParsedArgs
        getter positionals : Array(String)
        getter values : Hash(String, Array(String))
        getter flags : Set(String)

        def initialize(@positionals : Array(String), @values : Hash(String, Array(String)),
                       @flags : Set(String))
        end

        def flag?(name : String) : Bool
          @flags.includes?(name)
        end

        def value(name : String) : String?
          @values[name]?.try(&.last?)
        end

        def values_of(name : String) : Array(String)
          @values[name]? || [] of String
        end
      end

      class GlobalOptions
        property? json : Bool
        property? pretty : Bool
        property jq : String?
        property timeout : Time::Span
        property? verbose : Bool
        property config : String?
        property input : String?
        property? help : Bool

        def initialize(@json : Bool = false, @pretty : Bool = false, @jq : String? = nil,
                       @timeout : Time::Span = 30.seconds, @verbose : Bool = false,
                       @config : String? = nil, @input : String? = nil, @help : Bool = false)
        end
      end

      module Args
        COMMON_FLAGS = [
          FlagSpec.new("--json", [] of String, false, false, "Force JSON output"),
          FlagSpec.new("--pretty", [] of String, false, false, "Force human-readable table output"),
          FlagSpec.new("--jq", [] of String, true, false, "Filter JSON output with system jq", "FILTER"),
          FlagSpec.new("--timeout", [] of String, true, false, "Request timeout in seconds (default 30)", "SECONDS"),
          FlagSpec.new("--verbose", [] of String, false, false, "Trace IPC frames to stderr with sensitive fields redacted"),
          FlagSpec.new("--config", ["-c"], true, false, "Config file path (alias -c)", "PATH"),
          FlagSpec.new("--input", [] of String, true, false, "Read JSON object body from file or - for stdin", "PATH|-"),
          FlagSpec.new("--help", ["-h"], false, false, "Show help"),
        ]

        def self.flags(extra : Array(FlagSpec) = [] of FlagSpec) : Array(FlagSpec)
          COMMON_FLAGS + extra
        end

        def self.leading_option?(token : String) : Bool
          return false unless token.starts_with?("-")
          name = token.split('=', 2)[0]
          COMMON_FLAGS.any?(&.matches?(name))
        end

        def self.find_spec(name : String, flags : Array(FlagSpec)) : FlagSpec?
          flags.find(&.matches?(name))
        end

        # 秒/毫秒解析：--timeout 1 / 0.5 / 500ms / 2s；必须 > 0。
        def self.parse_timeout(raw : String, command : String = "") : Time::Span
          match = raw.match(/\A(\d+(?:\.\d+)?)(ms|s)?\z/)
          unless match
            raise Error.usage("invalid --timeout value: #{raw}", command: command,
              detail: "expected positive seconds (e.g. 30, 0.5, 500ms)")
          end
          amount = match[1].to_f
          unit = match[2]?
          span = unit == "ms" ? amount.milliseconds : amount.seconds
          raise Error.usage("--timeout must be greater than zero", command: command, detail: raw) if span <= Time::Span.zero
          span
        end

        def self.global_options(parsed : ParsedArgs, command : String = "") : GlobalOptions
          json = parsed.flag?("--json")
          pretty = parsed.flag?("--pretty")
          jq = parsed.value("--jq")
          if json && pretty
            raise Error.usage("options --json and --pretty are mutually exclusive", command: command)
          end
          if jq && pretty
            raise Error.usage("options --jq and --pretty are mutually exclusive", command: command)
          end
          timeout = parse_timeout(parsed.value("--timeout") || "30", command: command)
          GlobalOptions.new(
            json: json,
            pretty: pretty,
            jq: jq,
            timeout: timeout,
            verbose: parsed.flag?("--verbose"),
            config: parsed.value("--config"),
            input: parsed.value("--input"),
            help: parsed.flag?("--help"),
          )
        end
      end

      class ArgParser
        getter flags : Array(FlagSpec)
        getter command : String

        def initialize(@flags : Array(FlagSpec), @command : String = "")
        end

        # ameba:disable Metrics/CyclomaticComplexity — 通用 flag 解析循环（值/重复/未知/位置参数）
        def parse(args : Array(String)) : ParsedArgs
          positionals = [] of String
          values = {} of String => Array(String)
          flags = Set(String).new
          index = 0
          literal = false
          while index < args.size
            token = args[index]
            if literal
              positionals << token
              index += 1
              next
            end
            if token == "--"
              literal = true
              index += 1
              next
            end
            unless token.starts_with?("-") && token != "-"
              positionals << token
              index += 1
              next
            end

            name, inline_value = split_option(token)
            spec = Args.find_spec(name, @flags)
            unless spec
              raise Error.usage("unknown option: #{name}", command: @command, detail: token)
            end
            if spec.takes_value?
              value = if inline_value
                        inline_value
                      else
                        index += 1
                        candidate = args[index]?
                        if candidate.nil? || (candidate.starts_with?("-") && candidate != "-")
                          raise Error.usage("option #{name} requires a value", command: @command)
                        end
                        candidate
                      end
              if values.has_key?(spec.name) && !spec.repeatable?
                raise Error.usage("option #{name} specified more than once", command: @command)
              end
              (values[spec.name] ||= [] of String) << value
              index += 1
            else
              if inline_value
                raise Error.usage("option #{name} does not take a value", command: @command)
              end
              flags << spec.name
              index += 1
            end
          end
          ParsedArgs.new(positionals, values, flags)
        end

        private def split_option(token : String) : {String, String?}
          if idx = token.index('=')
            {token[0...idx], token[(idx + 1)..]}
          else
            {token, nil}
          end
        end
      end

      # --input 与具名 flag 的优先级/冲突规则（Proposal §3.6）：
      # 字段集合不相交时合并；同一字段由 --input 与具名 flag 同时提供 →
      # 参数错误（不静默覆盖/合并且保留任意一侧）。--input 支持 file 或 -。
      module Input
        def self.read_json_object(path : String, stdin : IO, command : String = "") : Hash(String, JSON::Any)
          raw = if path == "-"
                  stdin.gets_to_end
                else
                  begin
                    File.read(path)
                  rescue ex : File::Error | IO::Error
                    raise Error.usage("cannot read --input file: #{path}", command: command, detail: ex.message.to_s)
                  end
                end
          parsed = begin
            JSON.parse(raw)
          rescue JSON::ParseException
            raise Error.usage("--input is not valid JSON", command: command, detail: path == "-" ? "stdin" : path)
          end
          object = parsed.as_h?
          unless object
            raise Error.usage("--input JSON must be an object", command: command, detail: path == "-" ? "stdin" : path)
          end
          object
        end

        def self.merge(input : Hash(String, JSON::Any), named : Hash(String, JSON::Any),
                       command : String = "", named_label : String = "named flag") : Hash(String, JSON::Any)
          conflicts = (input.keys & named.keys).sort
          unless conflicts.empty?
            raise Error.usage("conflicting input field(s): #{conflicts.join(", ")}", command: command,
              detail: "provided by both --input and #{named_label}")
          end
          merged = input.dup
          named.each { |key, value| merged[key] = value }
          merged
        end

        # 仅把显式给出（非 nil）的具名 flag 纳入冲突检查，未给的 flag 不参与。
        def self.merge_flag_values(input : Hash(String, JSON::Any), named : Hash(String, String?),
                                   command : String = "", named_label : String = "--param") : Hash(String, JSON::Any)
          explicit = {} of String => JSON::Any
          named.each do |key, value|
            explicit[key] = JSON::Any.new(value) unless value.nil?
          end
          merge(input, explicit, command: command, named_label: named_label)
        end
      end
    end
  end
end
