require "./context_bridge"
require "../platform/cli/gateway"

# Gateway 生产装配接线（M12.7-WP5 #1158；仅新增 src/plugins 文件，不改
# src/platform/cli/ 源码）：在既有 `context_builder_resolver` seam 缺省时，
# 从 GatewayPlugins 已装配的 §12 Dispatch + 当前 plugins.dir 构造 ContextBridge
# 并解析 plugin:<id>；显式注入的 resolver 仍然优先。
#
# 说明：Gateway 归档/闲置压缩仍走 WP4 之前的旧压缩器装配（src/sessions 与
# src/platform/cli 非本卡 scope）；SessionCompactor 插件经
# `Context::CompactionRuntime.resolve(..., resolver: bridge.compactor_resolver)`
# 装配，避免把插件摘要误标为 builtin。
module Sebas
  module Platform
    module CLI
      module GatewayContext
        @context_plugin_bridge : ::Sebas::Plugins::ContextBridge? = nil
        @context_plugin_bridge_dispatch_id : UInt64 = 0_u64

        private def resolve_builder_snapshot(config : Config::Config, agent_name : String,
                                             window : Int32) : ::Sebas::Context::BuilderSnapshot
          result = previous_def
          return result if @context_builder_resolver || result.ok? || result.builtin?
          plugin_id = result.plugin_id
          return result unless plugin_id
          bridge = context_plugin_bridge(config)
          return result unless bridge
          bridge.builder_snapshot(plugin_id)
        end

        private def context_plugin_bridge(config : Config::Config) : ::Sebas::Plugins::ContextBridge?
          dispatch = @plugin_dispatch
          return unless dispatch
          cached = @context_plugin_bridge
          if cached && @context_plugin_bridge_dispatch_id == dispatch.object_id
            return cached
          end
          dir = config.plugins.dir
          return unless dir
          plugins_dir = Path[dir]
          unless plugins_dir.absolute? || @config_path.empty?
            plugins_dir = Path[Path[@config_path].parent, plugins_dir]
          end
          catalog = ::Sebas::Plugins::ContextExtensions::Catalog.load(
            data_dir: @data_dir, plugins_dir: plugins_dir)
          bridge = ::Sebas::Plugins::ContextBridge.new(dispatch, catalog, store: @store)
          @context_plugin_bridge = bridge
          @context_plugin_bridge_dispatch_id = dispatch.object_id
          bridge
        end
      end
    end
  end
end
