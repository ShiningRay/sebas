module Sebas
  module Mcp
    module Bridge
      # 工具名非法（契约 §8.1）：拒绝注册，不静默修正、不加后缀。
      class NamingError < Exception
      end

      # `mcp.<server>.<tool>` 命名（契约 §8.1）：server 与 tool 都只允许
      # `[A-Za-z0-9_-]`，避免点号分隔歧义、空白、控制字符与反引号。
      module Naming
        IDENTIFIER = /\A[A-Za-z0-9][A-Za-z0-9_-]*\z/
        MAX_LENGTH = 128

        def self.qualified(server_id : String, tool_name : String) : String
          raise NamingError.new("MCP server id 非法：#{server_id.inspect}") unless valid?(server_id)
          raise NamingError.new("MCP tool 名非法：#{tool_name.inspect}") unless valid?(tool_name)
          "mcp.#{server_id}.#{tool_name}"
        end

        def self.valid?(value : String) : Bool
          !value.empty? && value.bytesize <= MAX_LENGTH && IDENTIFIER.matches?(value)
        end
      end
    end
  end
end
