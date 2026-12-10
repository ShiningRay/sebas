require "socket"
require "json"
require "random/secure"
require "../../tools/registry"
require "./principal"

module Sebas
  module Mcp
    module Server
      # `sebas mcp serve` 的 IPC 薄桥客户端（契约 §9.1）：NDJSON 握手后把
      # tools/call 转给 gateway 的 `mcp.tools.call`，由 gateway 侧 Executor
      # 执行——本进程不打开 SQLite。
      class IpcExecutor
        class BridgeError < Exception
        end

        def initialize(@host : String, @port : Int32, @token : String? = nil,
                       @timeout : Time::Span = 15.seconds)
        end

        def call(name : String, args : JSON::Any, principal : Principal) : Tools::ToolResult
          io = TCPSocket.new(@host, @port)
          io.read_timeout = @timeout
          begin
            io << {"type" => "hello", "protocol" => "sebas.ipc", "version" => 1,
                   "caps" => ["mcp.tools"], "token" => @token}.to_json << '\n'
            ack = io.gets('\n')
            raise BridgeError.new("IPC 握手无响应") unless ack
            raise BridgeError.new("IPC 握手被拒") unless JSON.parse(ack)["type"].try(&.as_s?) == "hello_ack"
            id = Random::Secure.hex(8)
            request = {
              "type"      => "mcp.tools.call",
              "id"        => id,
              "name"      => name,
              "arguments" => args,
              "principal" => {
                "session_key"   => principal.session_key,
                "account_id"    => principal.account_id,
                "event_id"      => principal.event_id(id),
                "approval_mode" => principal.approval_mode,
                "unattended"    => principal.unattended,
              },
            }
            io << request.to_json << '\n'
            read_result(io, id)
          ensure
            io.close rescue nil
          end
        end

        # tools/list：只取名字（schema 由 gateway 侧工具面决定，这里给最小 object schema）。
        def list(principal : Principal) : Array(ExposedTool)
          io = TCPSocket.new(@host, @port)
          io.read_timeout = @timeout
          begin
            io << {"type" => "hello", "protocol" => "sebas.ipc", "version" => 1,
                   "caps" => ["mcp.tools"], "token" => @token}.to_json << '\n'
            ack = io.gets('\n')
            raise BridgeError.new("IPC 握手被拒") unless ack && JSON.parse(ack)["type"].try(&.as_s?) == "hello_ack"
            id = Random::Secure.hex(8)
            io << {"type" => "mcp.tools.list", "id" => id,
                   "principal" => {"session_key" => principal.session_key, "account_id" => principal.account_id}}.to_json << '\n'
            loop do
              line = io.gets('\n')
              raise BridgeError.new("IPC 连接提前关闭") unless line
              frame = JSON.parse(line).as_h?
              next unless frame
              next unless frame["id"]?.try(&.as_s?) == id
              names = frame["payload"]?.try(&.as_h?).try(&.["tools"]?).try(&.as_a?) || [] of JSON::Any
              schema = JSON::Any.new({"type" => JSON::Any.new("object")} of String => JSON::Any)
              return names.map { |name| ExposedTool.new(name.as_s, "gateway 工具（经 Executor 执行）", schema) }
            end
          ensure
            io.close rescue nil
          end
        end

        private def read_result(io : TCPSocket, id : String) : Tools::ToolResult
          loop do
            line = io.gets('\n')
            raise BridgeError.new("IPC 连接提前关闭") unless line
            frame = JSON.parse(line).as_h?
            next unless frame
            next unless frame["id"]?.try(&.as_s?) == id
            return Tools::ToolResult.error(frame["error"]?.try(&.as_s?) || "IPC 调用失败") unless frame["ok"]?.try(&.as_bool?)
            payload = frame["payload"]?.try(&.as_h?) || {} of String => JSON::Any
            output = payload["output"]?.try(&.as_s?) || ""
            error = payload["error"]?.try(&.as_s?)
            return Tools::ToolResult.success(output) if payload["ok"]?.try(&.as_bool?)
            Tools::ToolResult.error(error || "工具执行失败")
          end
        end
      end
    end
  end
end
