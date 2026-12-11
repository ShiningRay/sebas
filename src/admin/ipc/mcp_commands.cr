require "json"
require "./protocol"
require "../../tools/executor"

module Sebas
  module Admin
    module IPC
      # MCP facade 的 IPC 薄桥（M8.3-WP8，契约 §9.1/§9.3）：`sebas mcp serve`
      # 只做协议翻译，不打开 SQLite；工具执行经 gateway 侧既有 Executor，
      # hook、L3 审批、副作用台账与预算全部复用。
      module McpCommands
        private record McpPrincipal,
          session_key : String, account_id : String, event_id : String,
          approval_mode : String, unattended : Bool

        private def parse_mcp_principal(frame : Frame) : McpPrincipal?
          table = frame.field("principal").try(&.as_h?)
          return unless table
          session_key = table["session_key"]?.try(&.as_s?)
          account_id = table["account_id"]?.try(&.as_s?)
          return unless session_key && account_id
          event_id = table["event_id"]?.try(&.as_s?) || "#{session_key}:mcp"
          approval_mode = table["approval_mode"]?.try(&.as_s?) || "deny"
          unattended = table["unattended"]?.try(&.as_bool?) != false
          McpPrincipal.new(session_key, account_id, event_id, approval_mode, unattended)
        end

        private def mcp_dispatch(frame : Frame) : String
          executor = @mcp_executor
          return error_response(frame.id, "mcp executor 未装配") unless executor
          principal = parse_mcp_principal(frame)
          return error_response(frame.id, "principal.session_key/account_id 必填") unless principal
          session_key = principal.session_key
          account_id = principal.account_id
          event_id = principal.event_id
          approval_mode = principal.approval_mode
          unattended = principal.unattended

          case frame.type
          when "mcp.tools.call"
            name = frame.field("name").try(&.as_s?)
            return error_response(frame.id, "name 必填") if name.nil? || name.empty?
            args = frame.field("arguments") || JSON::Any.new({} of String => JSON::Any)
            ctx = ::Sebas::Tools::ToolContext.new(
              session_key: session_key, account_id: account_id, event_id: event_id,
              store: @store, unattended: unattended, approval_mode: approval_mode)
            outcome = executor.run(name, args, ctx)
            ok_response(frame.id, {
              "ok"     => JSON::Any.new(outcome.ok),
              "output" => JSON::Any.new(outcome.output),
              "error"  => JSON::Any.new(outcome.error),
            } of String => JSON::Any)
          when "mcp.tools.list"
            lister = @mcp_tool_lister
            names = lister ? lister.call : [] of String
            ok_response(frame.id, {"tools" => JSON::Any.new(names.map { |name| JSON::Any.new(name) })})
          else
            error_response(frame.id, "unknown mcp command: #{frame.type}")
          end
        end
      end
    end
  end
end
