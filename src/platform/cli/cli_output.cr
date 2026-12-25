require "json"
require "process"
require "./cli_errors"
require "./cli_context"

# CLI 双模输出层（M12.5-WP1 #1055；Proposal §3.3/§3.4/§5）。
#
# - stdout 是 TTY 默认人读表格；非 TTY 默认 JSON；--json / --pretty 显式覆盖；
# - --jq 依赖系统 jq（缺失退出 2，不静默降级）；
# - 单对象 vs NDJSON 事件流分开处理：事件流不合并、不改序；
# - 颜色只在 stdout 是 TTY 且未设 NO_COLOR 时启用。
module Sebas
  module Platform
    module CLI
      record OutputOptions,
        json : Bool,
        pretty : Bool,
        jq : String?,
        tty : Bool,
        no_color : Bool,
        verbose : Bool do
        def json_output? : Bool
          return true if json || !jq.nil?
          return false if pretty
          !tty
        end

        def table_output? : Bool
          !json_output?
        end

        def color? : Bool
          tty && !no_color && table_output?
        end

        def self.from(options : GlobalOptions, tty : Bool, no_color : Bool) : OutputOptions
          OutputOptions.new(
            json: options.json?,
            pretty: options.pretty?,
            jq: options.jq,
            tty: tty,
            no_color: no_color,
            verbose: options.verbose?,
          )
        end
      end

      module Jq
        def self.available? : Bool
          !Process.find_executable("jq").nil?
        end

        def self.ensure_available!(command : String = "") : String
          path = Process.find_executable("jq")
          return path if path
          raise Error.usage("--jq requires system jq, which was not found on PATH", command: command,
            detail: "install jq or omit --jq; no silent fallback is performed")
        end

        # 调用系统 jq。single 单对象使用 jq -r，事件流使用 jq -c -r 保持逐行；
        # 非零退出/执行失败按参数错误退出 2（不降级为原文输出）。
        def self.filter(input : String, filter : String, *, compact : Bool = false,
                        command : String = "") : String
          path = ensure_available!(command)
          args = [] of String
          args << "-c" if compact
          args << "-r"
          args << filter
          input_io = IO::Memory.new(input)
          output_io = IO::Memory.new
          error_io = IO::Memory.new
          status = begin
            Process.run(path, args, input: input_io, output: output_io, error: error_io)
          rescue ex : File::NotFoundError | IO::Error
            raise Error.usage("--jq requires system jq, which could not be executed", command: command,
              detail: ex.message.to_s)
          end
          unless status.success?
            detail = error_io.to_s.strip.lines.first? || "jq exited with status #{status.exit_code}"
            raise Error.usage("jq filter failed", command: command, detail: detail)
          end
          output_io.to_s
        end
      end

      module Table
        HEADER_COLOR = "1;36"
        KEY_COLOR    = "36"

        def self.colorize(text : String, code : String, color : Bool) : String
          color ? "\e[#{code}m#{text}\e[0m" : text
        end

        def self.cell(value : JSON::Any) : String
          case raw = value.raw
          when Nil
            "-"
          when String
            clean(raw)
          when Bool
            raw ? "true" : "false"
          when Int64, Float64
            raw.to_s
          else
            clean(value.to_json)
          end
        end

        def self.clean(text : String) : String
          text.gsub(/[\r\n\t]+/, " ")
        end

        def self.render(payload : JSON::Any, color : Bool) : String
          case raw = payload.raw
          when Array
            render_array(raw, color)
          when Hash
            render_object(raw, color)
          else
            cell(payload)
          end
        end

        def self.render_array(items : Array(JSON::Any), color : Bool) : String
          return "(empty)" if items.empty?
          if items.all?(&.as_h?)
            hashes = items.map(&.as_h)
            columns = [] of String
            hashes.each do |hash|
              hash.each_key { |key| columns << key unless columns.includes?(key) }
            end
            lines = [columns.map { |column| colorize(column, HEADER_COLOR, color) }.join('\t')]
            hashes.each do |hash|
              lines << columns.map { |column| cell(hash[column]? || JSON::Any.new(nil)) }.join('\t')
            end
            lines.join('\n')
          else
            items.map { |item| cell(item) }.join('\n')
          end
        end

        def self.render_object(hash : Hash(String, JSON::Any), color : Bool) : String
          if hash.size == 1
            value = hash.values.first
            if array = value.raw.as?(Array)
              if array.empty? || array.all?(&.as_h?)
                return render_array(array, color)
              end
            end
          end
          lines = [] of String
          hash.each do |field, item|
            lines << "#{colorize(field, KEY_COLOR, color)}\t#{cell(item)}"
          end
          lines.join('\n')
        end
      end

      module Output
        alias TableRenderer = Proc(JSON::Any, Bool, String)

        def self.write_single(payload : JSON::Any, options : OutputOptions, stdout : IO,
                              table : TableRenderer? = nil, command : String = "") : Nil
          if options.json_output?
            text = payload.to_json
            if filter = options.jq
              text = Jq.filter(text, filter, command: command)
            end
            stdout.print(text)
            stdout.print("\n") unless text.empty? || text.ends_with?("\n")
          else
            renderer = table || ->(value : JSON::Any, color : Bool) { Table.render(value, color) }
            stdout.puts renderer.call(payload, options.color?)
          end
          stdout.flush
        end

        # 事件流输出：默认按 NDJSON 原样逐行（不缓存/不重排/不合并）；
        # --pretty 仅对每条事件独立缩进美化；--jq 逐事件应用过滤器。
        def self.write_event_line(line : String, options : OutputOptions, stdout : IO,
                                  command : String = "") : Nil
          if options.pretty
            parsed = begin
              JSON.parse(line)
            rescue JSON::ParseException
              raise Error.connection("invalid event frame from gateway", command: command)
            end
            stdout.puts parsed.to_pretty_json
          elsif filter = options.jq
            filtered = Jq.filter(line, filter, compact: true, command: command)
            unless filtered.empty?
              stdout.print(filtered)
              stdout.print("\n") unless filtered.ends_with?("\n")
            end
          else
            stdout.puts line
          end
          stdout.flush
        end
      end
    end
  end
end
