require "set"
require "../../admin/service/mcp_view"

module Sebas
  module Platform
    module CLI
      # M12-WP3 #1018：把当前 RuntimeSnapshot 只读端口注入共享服务。
      # IPC 与 admin HTTP 共用同一可调用点；每次读实时取 @mcp_runtime，不缓存副本。
      module GatewayMcpAdmin
        private def wire_mcp_admin : Nil
          reserved = -> do
            names = Set(String).new
            @tools_registry.names.each { |name| names.add(name) }
            @plugin_tool_names.each { |name| names.add(name) }
            names
          end
          @ipc.commands.mcp_view = ::Sebas::Admin::Service::McpView.new(
            -> { @mcp_runtime }, reserved)
        end
      end
    end
  end
end
