require "../bridge/naming"
require "./errors"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # M12-WP1 #1016：Client 配置的 token_ref 是 `mcp/<server>/<alias>` 稳定
      # vault 别名，不是 `TokenRef.build` 的 colon+digest 内部规范形。
      #
      # 这里只做静态形状/标识符校验：不调用 `TokenRef.parse`（会丢失 issuer/
      # resource 绑定），不访问网络、不读取 vault。WP2 从 metadata 取得
      # issuer/resource 后，再以同一 server/alias 构造完整 bound ref。
      module ClientTokenRef
        extend self

        # 返回错误信息；合法返回 nil。
        def validate(value : String, server_id : String) : String?
          return "格式应为 mcp/<server>/<alias>" if value.empty? || value.ends_with?('/')
          parts = value.split('/')
          unless parts.size == 3 && parts[0] == "mcp"
            return "格式应为 mcp/<server>/<alias>"
          end
          server = parts[1]
          alias_name = parts[2]
          unless Bridge::Naming.valid?(server)
            return "server 段非法：#{server.inspect}"
          end
          unless server == server_id
            return "server 段 #{server.inspect} 与配置 key #{server_id.inspect} 不一致"
          end
          unless Bridge::Naming.valid?(alias_name)
            return "alias 非法：#{alias_name.inspect}（仅允许标识符，最长 128 字节）"
          end
          nil
        end

        def valid?(value : String, server_id : String) : Bool
          validate(value, server_id).nil?
        end

        # 仅返回合法 slash 别名中的 alias 段；不构造 TokenRef，不丢 issuer/resource。
        def alias_of(value : String) : String?
          return if value.empty? || value.ends_with?('/')
          parts = value.split('/')
          return unless parts.size == 3 && parts[0] == "mcp"
          return unless Bridge::Naming.valid?(parts[1]) && Bridge::Naming.valid?(parts[2])
          parts[2]
        end

        # M12-WP2 #1017：从 metadata 取得 issuer/resource 后，以同一 server/alias
        # 显式构造带完整绑定的 ref；alias 写入 TokenRef#digest 字段，使
        # McpTokenStore 命中同一 `mcp/<server>/<alias>` slash vault 路径。
        def bound_ref(server_id : String, alias_name : String,
                      issuer : String, resource : String) : TokenRef
          unless Bridge::Naming.valid?(server_id)
            raise TokenRefError.new("server_id 非法")
          end
          unless Bridge::Naming.valid?(alias_name)
            raise TokenRefError.new("alias 非法")
          end
          raise TokenRefError.new("issuer 不能为空") if issuer.empty?
          raise TokenRefError.new("resource 不能为空") if resource.empty?
          TokenRef.new(server_id, issuer, resource, alias_name)
        end
      end
    end
  end
end
