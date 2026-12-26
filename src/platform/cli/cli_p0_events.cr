# frozen_string_literal: true

require "json"
require "random/secure"
require "./cli_args"
require "./cli_errors"
require "./cli_context"
require "./cli_output"
require "./cli_ipc"
require "./cli_redactor"
require "./cli_help"

# `sebas events subscribe [--limit <n>] [--duration <secs>]`（M12.5-WP2 #1056；
# Proposal #419 §5 / §4.1）：握手协商 events.subscribe 后同连接流式消费。
# 有界收口：limit 收满即退 0；duration 到时退 0 并向 stderr 输出已收条数；
# 两者同用先到先收口；都缺省按 30s。事件行 NDJSON 原样输出，不缓存/不重排；
# 断连退 3 且保留已输出。
module Sebas
  module Platform
    module CLI
      module P0Events
        extend self

        DEFAULT_DURATION = 30.seconds
        IPC_COMMAND      = "events.subscribe"

        LIMIT_FLAG = FlagSpec.new("--limit", [] of String, true, false,
          "Stop successfully after receiving N events", "N")
        DURATION_FLAG = FlagSpec.new("--duration", [] of String, true, false,
          "Stop successfully after S seconds (default 30)", "SECS")

        def flags : Array(FlagSpec)
          Args.flags([LIMIT_FLAG, DURATION_FLAG])
        end

        def help_text : String
          CommandCatalog.help_text(["events"]) ||
            "usage: sebas events subscribe [--limit <n>] [--duration <secs>] [options]"
        end

        def resolve_window(limit_raw : String?, duration_raw : String?) : {Int32?, Time::Span?}
          limit = limit_raw ? parse_limit(limit_raw) : nil
          duration = duration_raw ? parse_duration(duration_raw) : nil
          duration = DEFAULT_DURATION if limit.nil? && duration.nil?
          {limit, duration}
        end

        def run(args : Array(String), global_config : String?, stdin : IO,
                stdout : IO, stderr : IO) : Int32
          parsed = ArgParser.new(flags, "events subscribe").parse(args)
          options = Args.global_options(parsed, IPC_COMMAND)
          if options.help?
            stdout.puts help_text
            return ExitCodes::OK
          end
          validate_positionals(parsed.positionals)
          if options.input
            raise Error.usage("--input is not supported for events subscribe", command: IPC_COMMAND)
          end
          limit, duration = resolve_window(parsed.value("--limit"), parsed.value("--duration"))
          Jq.ensure_available!(IPC_COMMAND) if options.jq
          context = Context.resolve(explicit_config: options.config || global_config)
          output_options = OutputOptions.from(options, stdout.tty?, context.no_color?)
          transport = Transport.new(context, options.timeout, options.verbose?, stderr, command: IPC_COMMAND)
          begin
            consume(transport, limit, duration, output_options, options.verbose?, stdout, stderr)
          ensure
            transport.close
          end
        rescue ex : Error
          ex.command = IPC_COMMAND if ex.command.empty?
          ex.write(stderr)
          ex.exit_code
        rescue ex : ::Exception
          err = Error.ipc("command failed", command: IPC_COMMAND, detail: ex.message.to_s)
          err.write(stderr)
          err.exit_code
        end

        private def validate_positionals(positionals : Array(String)) : Nil
          if positionals.empty?
            raise Error.usage("missing events subcommand", command: IPC_COMMAND, detail: "available: subscribe")
          end
          if positionals.first != "subscribe"
            raise Error.usage("unknown events subcommand: #{positionals.first}", command: IPC_COMMAND,
              detail: "available: subscribe")
          end
          if extra = positionals[1]?
            raise Error.usage("unexpected argument: #{extra}", command: IPC_COMMAND)
          end
        end

        private def parse_limit(raw : String) : Int32
          unless raw.matches?(/\A\d+\z/)
            raise Error.usage("--limit requires a positive integer", command: IPC_COMMAND, detail: raw)
          end
          value = raw.to_i64?
          unless value && value >= 1 && value <= Int32::MAX
            raise Error.usage("--limit requires a positive integer", command: IPC_COMMAND, detail: raw)
          end
          value.to_i32
        end

        private def parse_duration(raw : String) : Time::Span
          unless raw.matches?(/\A\d+(?:\.\d+)?\z/)
            raise Error.usage("--duration requires positive seconds", command: IPC_COMMAND, detail: raw)
          end
          seconds = raw.to_f
          unless seconds.finite? && seconds > 0.0
            raise Error.usage("--duration requires positive seconds", command: IPC_COMMAND, detail: raw)
          end
          seconds.seconds
        end

        # ameba:disable Metrics/CyclomaticComplexity — 流式读循环：ack/事件/收口/断连
        private def consume(transport : Transport, limit : Int32?, duration : Time::Span?,
                            output_options : OutputOptions, verbose : Bool,
                            stdout : IO, stderr : IO) : Int32
          client = transport.client
          sub_id = Random::Secure.hex(6)
          frame = {"type" => JSON::Any.new(IPC_COMMAND), "id" => JSON::Any.new(sub_id)}
          verbose_frame(stderr, "request ->", frame) if verbose
          client.send_frame(frame)
          deadline = duration ? Time.instant + duration : nil
          subscribed = false
          count = 0
          loop do
            if deadline && Time.instant >= deadline
              duration_summary(stderr, count)
              return ExitCodes::OK
            end
            line = read_line(client, deadline)
            if line.nil?
              if deadline && Time.instant >= deadline
                duration_summary(stderr, count)
                return ExitCodes::OK
              end
              raise Error.connection("gateway connection closed during event stream", command: IPC_COMMAND)
            end
            next if line.empty?
            if subscribed
              count += 1
              emit_line(line, output_options, verbose, stdout, stderr)
              return ExitCodes::OK if limit && count >= limit
              next
            end
            frame_data = parse_frame(line)
            unless frame_data
              raise Error.connection("invalid frame from gateway during event stream", command: IPC_COMMAND)
            end
            if response_frame?(frame_data, sub_id)
              if frame_data["ok"]?.try(&.as_bool?) == true
                subscribed = true
                verbose_frame(stderr, "response <-", frame_data) if verbose
                next
              end
              code, error, detail = ExitMapper.classify_error(IPC_COMMAND, frame_data)
              raise Error.new(code, error, command: IPC_COMMAND, detail: detail)
            end
            event_type = frame_data["type"]?.try(&.as_s?)
            if event_type == "event" || event_type.try(&.starts_with?("event.")) == true
              count += 1
              emit_line(line, output_options, verbose, stdout, stderr)
              return ExitCodes::OK if limit && count >= limit
              next
            end
            # 订阅 ack 之前收到的非事件帧（非本请求响应）忽略，不等待其阻塞收口。
          end
        end

        private def read_line(client : ::Sebas::Admin::TUI::Client, deadline : Time::Instant?) : String?
          wait = 0.5.seconds
          if deadline
            remaining = deadline - Time.instant
            return if remaining <= Time::Span.zero
            wait = remaining if remaining < wait
          end
          client.read_line_raw(wait)
        rescue IO::TimeoutError
          ""
        rescue ex : IO::Error | Socket::Error
          raise Error.connection("gateway connection closed during event stream",
            command: IPC_COMMAND, detail: ex.message.to_s)
        end

        private def parse_frame(line : String) : Hash(String, JSON::Any)?
          JSON.parse(line).as_h?
        rescue JSON::ParseException
          nil
        end

        private def response_frame?(frame : Hash(String, JSON::Any), sub_id : String) : Bool
          frame["type"]?.try(&.as_s?) == "response" && frame["id"]?.try(&.as_s?) == sub_id
        end

        private def emit_line(line : String, options : OutputOptions, verbose : Bool,
                              stdout : IO, stderr : IO) : Nil
          if verbose
            stderr.puts "[verbose] event <- #{Redactor.redact_line(line)}"
            stderr.flush
          end
          Output.write_event_line(line, options, stdout, command: IPC_COMMAND)
        end

        private def duration_summary(stderr : IO, count : Int32) : Nil
          stderr.puts "received #{count} events"
          stderr.flush
        end

        private def verbose_frame(stderr : IO, label : String, frame : Hash(String, JSON::Any)) : Nil
          stderr.puts "[verbose] #{label} #{Redactor.redact(frame).to_json}"
          stderr.flush
        end
      end
    end
  end
end
