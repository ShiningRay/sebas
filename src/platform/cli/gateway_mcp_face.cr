require "json"
require "../../version"
require "../../admin/http/server"
require "../../tools/executor"
require "../../mcp/server/facade"
require "../../mcp/server/http_handler"
require "../../mcp/server/principal"
require "../../tools/registry"
require "../../platform/keys/vault"

module Sebas
  module Platform
    module CLI
      # MCP 服务端挂载（M8.3-WP5 收尾，Proposal mcp-protocol-support §9.1）：
      # 把 Facade 挂到 gateway 现有 HTTP 监听器的独立路由（缺省 `/mcp`），
      # 用独立 Bearer token 鉴权——不复用 Admin token，也不经 loopback IPC。
      #
      # 首版只暴露工具面（resources/prompts 需要 catalog，契约 §6 未定义
      # gateway 侧目录来源，按空集处理并返回 Unknown* 错误）。
      module GatewayMcpFace
        extend self

        # gateway 启动期装配：把 Facade 挂到已有监听器；未启用/未取到 token 时
        # 什么也不做（保持原路由 404 口径）。executor 由 gateway 注入。
        def mount(http : ::Sebas::Admin::HTTP::Server, server : Config::McpServerConfig,
                  registry : ::Sebas::Tools::Registry, store : Store::Store,
                  vault : Keys::EncryptedFileVault, executor : ::Sebas::Tools::Executor) : Nil
          runner = ToolRunner.new do |name, args, ctx|
            outcome = executor.run(name, args, ctx)
            if outcome.ok
              ::Sebas::Tools::ToolResult.success(outcome.output)
            else
              ::Sebas::Tools::ToolResult.error(outcome.error || "工具执行失败")
            end
          end
          handler = build(server, registry, store, vault, runner)
          return unless handler
          http.mcp_path = server.http_path
          http.mcp_handler = handler
          Log.info { "MCP server mounted at #{server.http_path}" }
        end

        # token_ref 形态 `<channel_type>/<account_id>/<name>`，指向 vault 条目。
        # 解析失败或条目缺失返回 nil：调用方按「未装配」处理，不让 gateway 启动失败。
        def resolve_token(server : Config::McpServerConfig,
                          vault : Keys::EncryptedFileVault) : String?
          ref = server.auth.token_ref
          return unless ref
          parts = ref.split('/')
          return unless parts.size == 3
          token = vault.get(parts[0], parts[1], parts[2])
          return if token.nil? || token.empty?
          token
        rescue
          nil
        end

        # 工具执行入口由调用方注入（gateway 传 Executor 适配器，spec 传假实现），
        # 本模块只管协议面与 principal 映射。
        alias ToolRunner = Proc(String, JSON::Any, ::Sebas::Tools::ToolContext, ::Sebas::Tools::ToolResult)

        # 构建可直接挂到 Admin::HTTP::Server 的 handler；未启用/未取到 token 返回 nil。
        def build(server : Config::McpServerConfig, registry : ::Sebas::Tools::Registry,
                  store : Store::Store, vault : Keys::EncryptedFileVault,
                  runner : ToolRunner) : ::Sebas::Mcp::Server::HttpHandler?
          return unless server.enabled?
          token = resolve_token(server, vault)
          return unless token

          principal = ::Sebas::Mcp::Server::Principal.new(
            id: "gateway",
            agent_id: "main",
            account_id: "gateway",
            session_key: "mcp:gateway",
            allowed_tools: server.expose.tools,
            allowed_resources: server.expose.resources,
            allowed_prompts: server.expose.prompts,
            approval_mode: "manual",
            unattended: false)

          call = ->(name : String, arguments : JSON::Any, _p : ::Sebas::Mcp::Server::Principal) do
            ctx = ::Sebas::Tools::ToolContext.new(
              session_key: principal.session_key,
              account_id: principal.account_id,
              event_id: "mcp:gateway",
              store: store,
              unattended: principal.unattended,
              approval_mode: principal.approval_mode)
            runner.call(name, arguments, ctx)
          end

          lister = ->(_p : ::Sebas::Mcp::Server::Principal) do
            registry.names.compact_map do |name|
              next unless principal.tool_allowed?(name)
              tool = registry.find(name)
              next unless tool
              ::Sebas::Mcp::Server::ExposedTool.new(name, tool.description,
                JSON::Any.new({"type" => JSON::Any.new("object")}))
            end
          end

          resources = ->(_p : ::Sebas::Mcp::Server::Principal) do
            [] of ::Sebas::Mcp::Server::ExposedResource
          end
          reader = ->(uri : String, _p : ::Sebas::Mcp::Server::Principal) do
            raise ::Sebas::Mcp::Server::UnknownResource.new(uri)
          end
          prompts = ->(_p : ::Sebas::Mcp::Server::Principal) do
            [] of ::Sebas::Mcp::Server::ExposedPrompt
          end
          prompt_get = ->(name : String, _p : ::Sebas::Mcp::Server::Principal) do
            raise ::Sebas::Mcp::Server::UnknownPrompt.new(name)
          end

          facade = ::Sebas::Mcp::Server::Facade.new("sebas", Sebas::VERSION,
            call, lister, resources, reader, prompts, prompt_get)
          auth = ::Sebas::Mcp::Server::TokenAuth.new({token => principal})
          ::Sebas::Mcp::Server::HttpHandler.new(auth, facade, server.http_path)
        end
      end
    end
  end
end
