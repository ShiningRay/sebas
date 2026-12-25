require "http/server"
require "json"
require "../../mcp/server/auth"
require "../../mcp/server/catalog"
require "../../mcp/server/facade"
require "../../mcp/server/http_handler"
require "../../mcp/server/ipc_executor"
require "./mcp_token_command"
require "./mcp_servers_command"

module Sebas
  module Platform
    module CLI
      # `sebas mcp serve`（M8.3-WP8，契约 §9.1）：独立入口，作为薄 IPC client
      # 把外部 MCP client 的 tools/call 转给 gateway；本进程不打开 SQLite。
      module McpCommand
        Log = ::Sebas::Log.for("cli.mcp")

        USAGE = <<-TEXT
          用法：
            sebas mcp servers list
            sebas mcp servers get <server_id>
            sebas mcp token <set|delete|status> <channel_type>/<account_id>/<name>
            sebas mcp serve [选项]

            --port PORT            监听端口（默认 18792）
            --bind ADDR            监听地址（默认 127.0.0.1）
            --principals PATH      token→principal 的 JSON 文件
            --token-env NAME       单 principal 模式的 token 环境变量
            --agent-id ID          单 principal：agent_id
            --account-id ID        单 principal：account_id
            --session-key KEY      单 principal：固定 session_key
            --allow-tools LIST     单 principal：逗号分隔工具白名单（默认空）
            --catalog PATH         只读资源/提示词目录 JSON
            --ipc HOST:PORT        gateway IPC 地址（缺省时 tools/call 直接失败）
            --ipc-token-env NAME   IPC 写命令 token 环境变量
          TEXT

        record Options,
          port : Int32 = 18_792,
          bind : String = "127.0.0.1",
          principals : String? = nil,
          token_env : String = "SEBAS_MCP_TOKEN",
          agent_id : String? = nil,
          account_id : String? = nil,
          session_key : String? = nil,
          allow_tools : Array(String) = [] of String,
          catalog : String? = nil,
          ipc : {String, Int32}? = nil,
          ipc_token_env : String = "SEBAS_ADMIN_TOKEN"

        def self.run(args : Array(String), data_dir : Path? = nil) : Int32
          case args.first?
          when "serve" then serve(args[1..])
          when "servers"
            dir = data_dir
            unless dir
              STDERR.puts "无法确定数据目录（需要 --config 或 SEBAS_HOME）"
              return 1
            end
            McpServersCommand.run(args[1..], dir)
          when "token"
            dir = data_dir
            unless dir
              STDERR.puts "无法确定数据目录（需要 --config 或 SEBAS_HOME）"
              return 1
            end
            McpTokenCommand.run(args[1..], dir)
          when nil, "help", "--help", "-h"
            puts USAGE
            0
          else
            STDERR.puts "未知 mcp 子命令：#{args.first?}"
            1
          end
        end

        private def self.serve(args : Array(String)) : Int32
          options = parse_options(args)
          return 2 unless options
          auth = build_auth(options)
          return 2 unless auth
          ipc_client = options.ipc.try { |(host, port)| ::Sebas::Mcp::Server::IpcExecutor.new(host, port, ENV[options.ipc_token_env]?) }
          facade = build_facade(options, ipc_client)
          server = ::HTTP::Server.new([::Sebas::Mcp::Server::HttpHandler.new(auth, facade)])
          address = server.bind_tcp(options.bind, options.port)
          Log.info { "mcp serve listening on http://#{address} (#{auth.size} principal)" }
          puts "sebas mcp serve listening on http://#{address}"
          server.listen
          0
        rescue ex : Socket::BindError
          STDERR.puts "无法绑定监听端口：#{ex.message}"
          1
        end

        # ameba:disable Metrics/CyclomaticComplexity — 选项表逐项分派，分支即选项
        private def self.parse_options(args : Array(String)) : Options?
          options = Options.new
          index = 0
          while index < args.size
            value = args[index + 1]?
            case args[index]
            when "--port"          then options = options.copy_with(port: value.try(&.to_i?) || options.port)
            when "--bind"          then options = options.copy_with(bind: value || options.bind)
            when "--principals"    then options = options.copy_with(principals: value)
            when "--token-env"     then options = options.copy_with(token_env: value || options.token_env)
            when "--agent-id"      then options = options.copy_with(agent_id: value)
            when "--account-id"    then options = options.copy_with(account_id: value)
            when "--session-key"   then options = options.copy_with(session_key: value)
            when "--allow-tools"   then options = options.copy_with(allow_tools: (value || "").split(',').map(&.strip).reject(&.empty?))
            when "--catalog"       then options = options.copy_with(catalog: value)
            when "--ipc"           then options = options.copy_with(ipc: parse_host_port(value))
            when "--ipc-token-env" then options = options.copy_with(ipc_token_env: value || options.ipc_token_env)
            else
              STDERR.puts "未知选项：#{args[index]}"
              return
            end
            index += 2
          end
          options
        end

        private def self.build_auth(options : Options) : ::Sebas::Mcp::Server::TokenAuth?
          if path = options.principals
            return ::Sebas::Mcp::Server::TokenAuth.from_principals_json(File.read(path))
          end
          token = ENV[options.token_env]?
          agent_id = options.agent_id
          account_id = options.account_id
          session_key = options.session_key
          unless token && agent_id && account_id && session_key
            STDERR.puts "缺少 principal 配置：--principals，或 --token-env/--agent-id/--account-id/--session-key"
            return
          end
          principal = ::Sebas::Mcp::Server::Principal.new(id: "single", agent_id: agent_id,
            account_id: account_id, session_key: session_key, allowed_tools: options.allow_tools)
          ::Sebas::Mcp::Server::TokenAuth.new({token => principal})
        rescue ex
          STDERR.puts "principal 配置无效：#{ex.message}"
          return
        end

        private def self.build_facade(options : Options, ipc : ::Sebas::Mcp::Server::IpcExecutor?) : ::Sebas::Mcp::Server::Facade
          executor = ->(name : String, arguments : JSON::Any, principal : ::Sebas::Mcp::Server::Principal) do
            client = ipc
            if client
              client.call(name, arguments, principal)
            else
              ::Sebas::Tools::ToolResult.error("MCP executor 未配置：需 --ipc host:port 指向 gateway")
            end
          end
          tool_lister = ->(principal : ::Sebas::Mcp::Server::Principal) do
            client = ipc
            client ? client.list(principal) : [] of ::Sebas::Mcp::Server::ExposedTool
          end
          catalog = options.catalog.try { |path| ::Sebas::Mcp::Server::StaticCatalog.load(path) }
          resources = ->(principal : ::Sebas::Mcp::Server::Principal) do
            current = catalog
            current ? current.resources(principal) : [] of ::Sebas::Mcp::Server::ExposedResource
          end
          reader = ->(uri : String, principal : ::Sebas::Mcp::Server::Principal) do
            current = catalog
            raise ::Sebas::Mcp::Server::UnknownResource.new(uri) unless current
            current.read(uri, principal)
          end
          prompts = ->(principal : ::Sebas::Mcp::Server::Principal) do
            current = catalog
            current ? current.prompts(principal) : [] of ::Sebas::Mcp::Server::ExposedPrompt
          end
          prompt_get = ->(name : String, principal : ::Sebas::Mcp::Server::Principal) do
            current = catalog
            raise ::Sebas::Mcp::Server::UnknownPrompt.new(name) unless current
            current.prompt(name, principal)
          end
          ::Sebas::Mcp::Server::Facade.new("sebas", Sebas::VERSION, executor, tool_lister,
            resources, reader, prompts, prompt_get)
        end

        private def self.parse_host_port(raw : String?) : {String, Int32}?
          return unless raw
          host, _, port = raw.rpartition(':')
          return if host.empty? || port.empty?
          parsed = port.to_i?
          return unless parsed
          {host, parsed}
        end
      end
    end
  end
end
