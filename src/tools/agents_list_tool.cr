# frozen_string_literal: true

require "json"
require "./registry"
require "../agents/agent_roster"
require "../platform/config/reload"

# agents.list 只读名册工具（M12.4-WP2 #1049，契约 agent-roster-discovery.md §5.3）：
# 每次调用读取 Config::CURRENT.get.agents（与 admin agents.list 同源，不缓存、
# 不读 AgentRegistry），输出字段闭集 JSON：{"agents":[{"id","display_name","category","tags"}]}。
module Sebas
  module Tools
    class AgentsListTool < Tool
      def initialize
        super("agents.list",
          "List configured agents (id/display_name/category/tags) to discover valid agent ids for message_agent",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        unless args.as_h?.try(&.empty?)
          return ToolResult.fail("agents.list takes no arguments", "invalid_args", ErrorCategory::Permanent)
        end

        entries = ::Sebas::Agents::AgentRoster.entries(::Sebas::Platform::Config::CURRENT.get.agents)
        output = JSON.build do |json|
          json.object do
            json.field "agents" do
              json.array do
                entries.each do |entry|
                  json.object do
                    json.field "id", entry.id
                    json.field "display_name", entry.display_name
                    json.field "category", entry.category
                    json.field "tags" do
                      json.array do
                        entry.tags.each { |tag| json.string(tag) }
                      end
                    end
                  end
                end
              end
            end
          end
        end
        ToolResult.success(output)
      end
    end
  end
end
