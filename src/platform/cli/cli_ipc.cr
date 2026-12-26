require "json"
require "random/secure"
require "../../admin/tui/client"
require "../../admin/ipc/protocol"
require "./cli_errors"
require "./cli_redactor"
require "./cli_context"

# CLI 到 gateway 的 IPC 传输层（M12.5-WP1 #1055；Proposal §3.1/§3.2/§3.4）。
#
# 复用 Admin::TUI::Client 的 discovery 解析、hello 握手与帧关联语义；
# 只负责把连接/握手/请求结果映射成固定退出码，并做 --verbose 帧往返
# 打码输出。不直连 SQLite、不复制业务认证。
module Sebas
  module Platform
    module CLI
      module ExitMapper
        # 只对可确定类别映射（Proposal §3.4）：
        # - 未认证：结构化 code/status=401 或 IPC 既有精确认证错误文案
        #   “<command> requires an authenticated hello handshake”；
        # - not found：仅显式登记的 (command, 精确文案) 映射；
        # - 其余 ok=false 一律 1，绝不按子串/启发式猜测。
        def self.classify_error(command : String, frame : Hash(String, JSON::Any)) : {Int32, String, String}
          error = frame["error"]?.try(&.as_s?) || "IPC error"
          code = frame["code"]?.try(&.as_s?)
          status = frame["status"]?.try(&.as_i?)
          auth = code == "unauthorized" || status == 401 ||
                 error == "#{command} requires an authenticated hello handshake"
          return {ExitCodes::AUTH, error, ""} if auth
          return {ExitCodes::NOT_FOUND, error, ""} if code == "not_found"
          if NotFoundRegistry.match?(command, error)
            return {ExitCodes::NOT_FOUND, error, ""}
          end
          {ExitCodes::IPC, error, ""}
        end
      end

      class Transport
        EMPTY_PAYLOAD = {} of String => JSON::Any
        @client : ::Sebas::Admin::TUI::Client?

        def initialize(@context : Context, @timeout : Time::Span, @verbose : Bool,
                       @stderr : IO, @command : String = "")
          @client = nil
        end

        def request(command : String, payload : Hash(String, JSON::Any) = EMPTY_PAYLOAD) : JSON::Any
          client = connect
          id = payload["id"]?.try(&.as_s?) || Random::Secure.hex(6)
          frame = {"type" => JSON::Any.new(command), "id" => JSON::Any.new(id)}
          payload.each { |key, value| frame[key] = value }
          log_frame("request ->", frame)
          outcome = begin
            client.request_outcome(command, payload, id: frame["id"].as_s, timeout: @timeout)
          rescue ex : IO::Error | Socket::Error
            raise Error.connection("gateway connection failed", command: @command, detail: ex.message.to_s)
          end
          if @verbose
            if response_frame = outcome.frame
              log_frame("response <-", response_frame)
            end
          end
          case outcome.status
          when :timeout
            raise Error.timeout("IPC request timed out after #{format_timeout(@timeout)}", command: command)
          when :closed
            raise Error.connection("gateway connection closed before response", command: command)
          when :protocol
            raise Error.connection("invalid frame from gateway", command: command)
          end
          response = outcome.frame || raise Error.connection("missing IPC response", command: command)
          reduce_response(command, response)
        end

        def close : Nil
          @client.try(&.close)
          @client = nil
        end

        # WP2 有界事件订阅等需要直接读原始行时复用已握手连接（不复制握手/发现）。
        def client : ::Sebas::Admin::TUI::Client
          connect
        end

        private def connect : ::Sebas::Admin::TUI::Client
          if existing = @client
            return existing
          end
          path = @context.discovery_path
          unless File.exists?(path)
            raise Error.connection("gateway discovery not found: #{path}", command: @command)
          end
          token = @context.token_overridden? ? @context.token_override : nil
          client = begin
            ::Sebas::Admin::TUI::Client.new(path, @timeout, token: token, connect_timeout: @timeout)
          rescue ex : JSON::ParseException | KeyError | TypeCastError
            raise Error.connection("invalid discovery file: #{path}", command: @command, detail: ex.message.to_s)
          rescue ex : ::Exception
            raise Error.connection("cannot connect to gateway", command: @command, detail: ex.message.to_s)
          end
          if @verbose
            hello = {
              "type"     => JSON::Any.new("hello"),
              "protocol" => JSON::Any.new(::Sebas::Admin::IPC::PROTOCOL),
              "version"  => JSON::Any.new(::Sebas::Admin::IPC::VERSION.to_i64),
              "caps"     => JSON::Any.new(::Sebas::Admin::IPC::CAPABILITIES.map { |cap| JSON::Any.new(cap) }),
              "token"    => JSON::Any.new(Redactor::MASK),
            }
            log_frame("request ->", hello)
          end
          ack = begin
            client.handshake
          rescue ex : ::Exception
            client.close
            raise Error.connection("gateway handshake failed", command: @command, detail: ex.message.to_s)
          end
          unless ack
            client.close
            raise Error.connection("gateway handshake failed", command: @command,
              detail: "no hello_ack (protocol mismatch, connection closed, or timeout)")
          end
          log_frame("response <-", ack) if @verbose
          @client = client
          client
        end

        private def reduce_response(command : String, frame : Hash(String, JSON::Any)) : JSON::Any
          if frame["ok"]?.try(&.as_bool?) == true
            return frame["payload"]? || JSON::Any.new(nil)
          end
          if frame["ok"]?.try(&.as_bool?) == false
            code, error, detail = ExitMapper.classify_error(command, frame)
            raise Error.new(code, error, command: command, detail: detail)
          end
          raise Error.connection("invalid IPC response frame", command: command)
        end

        private def log_frame(label : String, frame : Hash(String, JSON::Any)) : Nil
          return unless @verbose
          redacted = Redactor.redact(frame)
          @stderr.puts "[verbose] #{label} #{redacted.to_json}"
          @stderr.flush
        end

        private def format_timeout(span : Time::Span) : String
          seconds = span.total_seconds
          seconds == seconds.round.to_f ? "#{seconds.to_i}s" : "#{seconds}s"
        end
      end
    end
  end
end
