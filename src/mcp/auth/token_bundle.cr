require "json"
require "time"
require "./errors"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # 授权服务器签发的令牌集合。只允许写入 vault；日志/错误经 #inspect 脱敏。
      class TokenBundle
        include JSON::Serializable

        getter access_token : String
        getter refresh_token : String?
        getter token_type : String
        getter scope : String?
        getter expires_at : Time?
        getter issuer : String
        getter resource : String

        def initialize(@access_token : String, @issuer : String, @resource : String,
                       @refresh_token : String? = nil, @expires_at : Time? = nil,
                       @scope : String? = nil, @token_type : String = "Bearer")
        end

        def expired?(now : Time = Time.utc, skew : Time::Span = 60.seconds) : Bool
          at = @expires_at
          at.nil? ? false : at <= now + skew
        end

        # token 不跨 AS / 资源复用（§10.1）：读回时按绑定复核。
        def validate_binding!(issuer : String, resource : String) : Nil
          unless TokenRef.normalize(@issuer) == TokenRef.normalize(issuer)
            raise AuthError.new("令牌绑定的 issuer 与期望不符")
          end
          unless TokenRef.normalize(@resource) == TokenRef.normalize(resource)
            raise AuthError.new("令牌绑定的 resource 与期望不符")
          end
        end

        def inspect(io : IO) : Nil
          io << "#<TokenBundle issuer=" << @issuer
          io << " resource=" << @resource
          io << " expires_at=" << @expires_at.inspect << '>'
        end

        def to_s(io : IO) : Nil
          inspect(io)
        end
      end
    end
  end
end
