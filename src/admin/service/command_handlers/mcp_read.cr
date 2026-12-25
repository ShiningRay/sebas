# MCP Client 只读管理命令 handler（M12-WP3 #1018，契约 mcp-client-wiring.md §8.1）：
# 四条 GET 只读命令走共享服务，IPC 与 HTTP 只做传输适配；现有 mcp.tools.* 是
# Server Facade 专用 IPC 帧，不在此 registry 内，语义与认证路径不变。
require "../command_handler"

module Sebas
  module Admin
    module Service
      module CommandHandlers
        class McpServersListHandler < CommandHandler
          def name : String
            "mcp.servers.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.mcp_servers_list(params)
          end
        end

        class McpServersGetHandler < CommandHandler
          def name : String
            "mcp.servers.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.mcp_servers_get(params)
          end
        end

        class McpBridgeToolsListHandler < CommandHandler
          def name : String
            "mcp.bridge.tools.list"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.mcp_bridge_tools_list(params)
          end
        end

        class McpCallsGetHandler < CommandHandler
          def name : String
            "mcp.calls.get"
          end

          def http_method : String
            "GET"
          end

          def call(commands : Commands, params : Params) : Result?
            commands.mcp_calls_get(params)
          end
        end
      end
    end
  end
end
