# frozen_string_literal: true

require "../platform/config/schema"

# Agent 名册配置投影（M12.4-WP2 #1049，契约 agent-roster-discovery.md §5.3）：
# 只读取配置里的 agents 哈希并投影为固定四字段，按 id 字典序；不读 AgentRegistry、
# 磁盘或会话，不做 IO。工具 agents.list 与管理面 agents.list 共用本纯函数。
module Sebas
  module Agents
    module AgentRoster
      record Entry, id : String, display_name : String?, category : String?, tags : Array(String)

      def self.entries(agents : Hash(String, ::Sebas::Platform::Config::AgentConfig)) : Array(Entry)
        ids = agents.keys
        ids.sort!
        ids.map do |id|
          agent = agents[id]
          Entry.new(
            id: id,
            display_name: agent.display_name,
            category: agent.category,
            tags: agent.tags.dup,
          )
        end
      end
    end
  end
end
