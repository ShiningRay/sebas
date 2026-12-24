require "../../mcp/client/runtime_snapshot"
require "../../tools/executor"

module Sebas
  module Platform
    module CLI
      # M12-WP2 #1017：Gateway 的 MCP generation 装配与热更新单点。
      # 当前 RuntimeSnapshot 是 Engine/Face/管理面共享的唯一 MCP 目录与授权来源；
      # 不读取 Config::CURRENT 拼装 MCP 工具，不把 MCP 工具写进共享默认 registry。
      module GatewayMcpClient
        private def init_mcp_runtime : Nil
          options = build_mcp_options
          @mcp_drain_timeout = options.drain_timeout
          @mcp_runtime = ::Sebas::Mcp::Client::RuntimeSnapshot.prepare(
            1_i64, @config.mcp, options)
          @mcp_generation = 1_i64
        end

        private def build_mcp_options : ::Sebas::Mcp::Client::Manager::Options
          base = @mcp_manager_options || ::Sebas::Mcp::Client::Manager::Options.new
          options = ::Sebas::Mcp::Client::Manager::Options.new
          options.vault = @vault
          options.process_registry = base.process_registry
          options.token_store = base.token_store
          options.http_transport_factory = base.http_transport_factory
          options.allow_loopback_http_for_tests = base.allow_loopback_http_for_tests?
          options.test_allowed_addresses = base.test_allowed_addresses.dup
          options.dns_resolver = base.dns_resolver
          options.auth_metadata = base.auth_metadata.dup
          options.auth_token_endpoints = base.auth_token_endpoints.dup
          options.drain_timeout = base.drain_timeout
          options.reconnect_base = base.reconnect_base
          options.reconnect_max = base.reconnect_max
          options.initial_wait = base.initial_wait
          options
        end

        private def prepare_mcp_candidate(new_config : Config::Config) : ::Sebas::Mcp::Client::RuntimeSnapshot
          ::Sebas::Mcp::Client::RuntimeSnapshot.prepare(
            @mcp_generation + 1, new_config.mcp, build_mcp_options)
        end

        private def commit_mcp_candidate(candidate : ::Sebas::Mcp::Client::RuntimeSnapshot,
                                         new_config : Config::Config) : Nil
          old = @mcp_runtime
          candidate.commit!
          @mcp_runtime = candidate
          @mcp_generation = candidate.generation
          @config = new_config
          return unless old
          old.seal!
          old.drain!(@mcp_drain_timeout)
          old.stop!
        end

        private def build_workflow_mcp_executor(agent_id : String) : Tools::Executor
          agent = @config.agents[agent_id]? ||
                  raise "MCP workflow executor: unknown agent '#{agent_id}'"
          face = build_tool_face(agent_id, agent)
          Tools::Executor.new(face.effective, @channels, @hook_bus)
        end

        # 只读查询端口（供 WP3 管理面/测试读取当前 generation 快照）。
        def mcp_runtime : ::Sebas::Mcp::Client::RuntimeSnapshot
          @mcp_runtime || raise "MCP runtime 未初始化"
        end
      end
    end
  end
end
