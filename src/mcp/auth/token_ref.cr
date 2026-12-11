require "digest/sha256"
require "./errors"

module Sebas
  module Mcp
    module Auth
      # 配置里只保存 token_ref（不透明、不可逆），令牌本体在 vault。
      # ref 绑定 (server_id, issuer, resource)：跨 AS 或跨资源复用即校验失败。
      struct TokenRef
        getter server_id : String
        getter issuer : String
        getter resource : String
        getter digest : String

        def initialize(@server_id : String, @issuer : String, @resource : String, @digest : String)
        end

        def self.build(server_id : String, issuer : String, resource : String) : self
          raise TokenRefError.new("server_id 不能为空") if server_id.empty?
          raise TokenRefError.new("issuer 不能为空") if issuer.empty?
          raise TokenRefError.new("resource 不能为空") if resource.empty?
          digest = Digest::SHA256.hexdigest("#{normalize(issuer)}\n#{normalize(resource)}")[0, 16]
          new(server_id, issuer, resource, digest)
        end

        # 只用于显示/解析；解析出的 ref 不再携带 issuer/resource 绑定。
        def self.parse(value : String) : self
          parts = value.split(':')
          unless parts.size == 3 && parts[0] == "mcp"
            raise TokenRefError.new("token_ref 格式应为 mcp:<server>:<digest>")
          end
          new(parts[1], "", "", parts[2])
        end

        def self.normalize(value : String) : String
          value.strip.chomp('/')
        end

        def to_s(io : IO) : Nil
          io << "mcp:" << @server_id << ':' << @digest
        end
      end
    end
  end
end
