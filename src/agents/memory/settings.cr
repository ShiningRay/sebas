# frozen_string_literal: true

require "../../platform/config/schema"
require "../../platform/config/duration"

module Sebas
  module Agents
    module Memory
      # 记忆相关配置的唯一继承链解析点（M11.3-WP1 #956，契约 §4.7 / E18）：
      # 内置默认 → gateway.memory → agents.<id>.memory，字段可空逐字段回退。
      # 既有 memory.window（turn 历史尾部条数）不在此链内，语义保持不变。
      module Settings
        DEFAULT_INJECT_ENABLED      = true
        DEFAULT_INJECT_SOUL         = 4000
        DEFAULT_INJECT_MEMORY       = 2000
        DEFAULT_INJECT_USER         = 1000
        DEFAULT_CONSOLIDATE_ENABLED = true
        DEFAULT_CONSOLIDATE_WINDOW  = 50
        DEFAULT_CONSOLIDATE_IDLE    = 30.minutes
        DEFAULT_HISTORY_MAX_LINES   = 2000
        DEFAULT_HISTORY_ENTRY_CHARS =  200

        record InjectSettings, enabled : Bool, soul : Int32, memory : Int32, user : Int32
        record ConsolidateSettings, enabled : Bool, window : Int32, idle_after : ::Time::Span
        record HistorySettings, max_lines : Int32, entry_chars : Int32

        record Resolved,
          inject : InjectSettings,
          consolidate : ConsolidateSettings,
          history : HistorySettings

        def self.resolve(config : ::Sebas::Platform::Config::Config, agent_id : String) : Resolved
          agent_memory = config.agents[agent_id]?.try(&.memory)
          gateway_memory = config.gateway.memory
          agent_inject = agent_memory.try(&.inject)
          gateway_inject = gateway_memory.try(&.inject)
          agent_consolidate = agent_memory.try(&.consolidate)
          gateway_consolidate = gateway_memory.try(&.consolidate)
          agent_history = agent_memory.try(&.history)
          gateway_history = gateway_memory.try(&.history)

          inject = InjectSettings.new(
            resolve_bool(agent_inject.try(&.enabled), gateway_inject.try(&.enabled), DEFAULT_INJECT_ENABLED),
            resolve_int(agent_inject.try(&.soul), gateway_inject.try(&.soul), DEFAULT_INJECT_SOUL),
            resolve_int(agent_inject.try(&.memory), gateway_inject.try(&.memory), DEFAULT_INJECT_MEMORY),
            resolve_int(agent_inject.try(&.user), gateway_inject.try(&.user), DEFAULT_INJECT_USER),
          )
          consolidate = ConsolidateSettings.new(
            resolve_bool(agent_consolidate.try(&.enabled), gateway_consolidate.try(&.enabled),
              DEFAULT_CONSOLIDATE_ENABLED),
            resolve_int(agent_consolidate.try(&.window), gateway_consolidate.try(&.window),
              DEFAULT_CONSOLIDATE_WINDOW),
            resolve_duration(agent_consolidate.try(&.idle_after), gateway_consolidate.try(&.idle_after),
              DEFAULT_CONSOLIDATE_IDLE),
          )
          history = HistorySettings.new(
            resolve_int(agent_history.try(&.max_lines), gateway_history.try(&.max_lines),
              DEFAULT_HISTORY_MAX_LINES),
            resolve_int(agent_history.try(&.entry_chars), gateway_history.try(&.entry_chars),
              DEFAULT_HISTORY_ENTRY_CHARS),
          )
          Resolved.new(inject, consolidate, history)
        end

        # Bool 的 false 是有效覆盖，必须按 nil 判而不能用 `||` 回退。
        private def self.resolve_bool(agent_value : Bool?, gateway_value : Bool?, fallback : Bool) : Bool
          return agent_value unless agent_value.nil?
          return gateway_value unless gateway_value.nil?
          fallback
        end

        private def self.resolve_int(agent_value : Int32?, gateway_value : Int32?, fallback : Int32) : Int32
          return agent_value unless agent_value.nil?
          return gateway_value unless gateway_value.nil?
          fallback
        end

        private def self.resolve_duration(agent_value : String?, gateway_value : String?,
                                          fallback : ::Time::Span) : ::Time::Span
          parse_duration(agent_value) || parse_duration(gateway_value) || fallback
        end

        private def self.parse_duration(raw : String?) : ::Time::Span?
          return if raw.nil?
          ::Sebas::Platform::Config::Duration.parse(raw)
        end
      end
    end
  end
end
