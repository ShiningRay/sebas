require "../../platform/config/schema"
require "./contract"

# 上下文管理配置继承单点解析（M12.7-WP1 #1154，契约 §5.1）：
# 内置默认 → 顶层 context → agents.<id>.context；逐字段继承，未写字段沿链回退。
# 装载期校验在 Config::Loader；此处只解析已通过校验的 Config 快照。
module Sebas
  module Context
    module Settings
      record Resolved,
        builder : String,
        compactor : String,
        on_error : String,
        budget_tokens : Int32 do
        def builder_plugin_id : String?
          Settings.plugin_id(builder)
        end

        def compactor_plugin_id : String?
          Settings.plugin_id(compactor)
        end

        def builtin_builder? : Bool
          builder == BUILTIN
        end

        def builtin_compactor? : Bool
          compactor == BUILTIN
        end

        def plugin_ids : Array(String)
          ids = [] of String
          if id = builder_plugin_id
            ids << id
          end
          if id = compactor_plugin_id
            ids << id unless ids.includes?(id)
          end
          ids
        end

        def fallback_to_builtin? : Bool
          on_error == ON_ERROR_BUILTIN
        end
      end

      def self.resolve(config : ::Sebas::Platform::Config::Config,
                       agent_id : String) : Resolved
        agent = config.agents[agent_id]?.try(&.context)
        resolve(config.context, agent)
      end

      def self.resolve(config : ::Sebas::Platform::Config::Config) : Resolved
        resolve(config.context, nil)
      end

      def self.resolve(global : ::Sebas::Platform::Config::ContextConfig?,
                       agent : ::Sebas::Platform::Config::ContextConfig?) : Resolved
        builder = agent.try(&.builder) || global.try(&.builder) || BUILTIN
        compactor = agent.try(&.compactor) || global.try(&.compactor) || BUILTIN
        on_error = agent.try(&.on_error) || global.try(&.on_error) || ON_ERROR_FAIL_CLOSED
        budget = agent.try(&.budget_tokens) || global.try(&.budget_tokens) || 0
        Resolved.new(builder, compactor, on_error, budget)
      end

      def self.resolve_global(config : ::Sebas::Platform::Config::Config) : Resolved
        resolve(config)
      end

      def self.effective(config : ::Sebas::Platform::Config::Config,
                         agent_id : String) : Resolved
        resolve(config, agent_id)
      end

      def self.plugin_id(value : String) : String?
        return unless value.starts_with?(PLUGIN_PREFIX)
        id = value[PLUGIN_PREFIX.size..]
        id unless id.empty?
      end
    end
  end
end
