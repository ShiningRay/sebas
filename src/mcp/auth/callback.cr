require "uri"
require "./errors"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # 授权回调：只接受环回 http 地址，iss 必须与发现到的授权服务器一致。
      module Callback
        def self.loopback?(uri : URI) : Bool
          return false unless uri.scheme == "http"
          host = uri.host.to_s.downcase
          %w[127.0.0.1 ::1 localhost].includes?(host) && (uri.port || 0) > 0
        end

        def self.validate_redirect_uri!(value : String) : URI
          uri = begin
            URI.parse(value)
          rescue URI::Error
            raise AuthError.new("回调地址不是合法 URL")
          end
          raise AuthError.new("回调地址必须是环回 http 地址") unless loopback?(uri)
          if uri.user || uri.password || uri.fragment
            raise AuthError.new("回调地址不得携带 userinfo 或 fragment")
          end
          uri
        end

        def self.validate_issuer!(iss : String?, expected : String) : Nil
          raise AuthError.new("回调缺少 iss") if iss.nil? || iss.empty?
          unless TokenRef.normalize(iss) == TokenRef.normalize(expected)
            raise AuthError.new("回调 iss 与授权服务器不符")
          end
        end
      end
    end
  end
end
