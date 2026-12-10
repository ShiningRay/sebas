require "json"

module Sebas
  module Mcp
    module Server
      # 外部 MCP principal（契约 §9.2）：每个 OAuth client / token 映射到显式
      # principal；未配置 principal 的凭据一律拒绝。工具参数不能覆盖 principal。
      record Principal,
        id : String,
        agent_id : String,
        account_id : String,
        session_key : String,
        allowed_tools : Array(String) = [] of String,
        allowed_resources : Array(String) = [] of String,
        allowed_prompts : Array(String) = [] of String,
        approval_mode : String = "deny",
        unattended : Bool = true do
        include JSON::Serializable

        def tool_allowed?(name : String) : Bool
          allowed_tools.includes?(name)
        end

        def resource_allowed?(uri : String) : Bool
          allowed_resources.includes?(uri)
        end

        def prompt_allowed?(name : String) : Bool
          allowed_prompts.includes?(name)
        end

        # 请求 id 派生 event_id（契约 §9.2）；同一 JSON-RPC id 重放得到同一值。
        def event_id(request_id : String) : String
          "#{id}:#{request_id}"
        end
      end

      # 解析 principals JSON：`{"<token>": {principal 字段}}`。token 只作键，
      # 不回显、不落日志。
      def self.parse_principals(raw : String) : Hash(String, Principal)
        table = JSON.parse(raw).as_h?
        raise ArgumentError.new("principals 必须是 JSON 对象") unless table
        table.reduce({} of String => Principal) do |acc, (token, value)|
          raise ArgumentError.new("principal #{token.inspect} 必须是对象") unless value.as_h?
          acc[token] = Principal.from_json(value.to_json)
          acc
        end
      end
    end
  end
end
