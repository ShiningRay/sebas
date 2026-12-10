module Sebas
  module Mcp
    module Auth
      # 授权失败基类：消息不得包含令牌、授权码或 PKCE verifier（§10.1）。
      class AuthError < ::Exception; end

      class MetadataError < AuthError; end

      class StateError < AuthError; end

      class TokenRefError < AuthError; end
    end
  end
end
