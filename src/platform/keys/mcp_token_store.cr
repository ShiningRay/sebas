require "../keys/vault"
require "../../mcp/auth/secret_store"
require "../../mcp/auth/token_ref"

module Sebas
  module Platform
    module Keys
      # vault 适配：MCP 令牌按 (server_id, digest) 命名空间存放，
      # 配置只持有 token_ref，令牌明文不出现在配置/日志。
      class McpTokenStore < ::Sebas::Mcp::Auth::SecretStore
        CHANNEL = "mcp"

        def initialize(@vault : Vault)
        end

        def get(ref : ::Sebas::Mcp::Auth::TokenRef) : String?
          @vault.get(CHANNEL, ref.server_id, ref.digest)
        end

        def set(ref : ::Sebas::Mcp::Auth::TokenRef, value : String) : Nil
          @vault.set(CHANNEL, ref.server_id, ref.digest, value)
        end

        def delete(ref : ::Sebas::Mcp::Auth::TokenRef) : Nil
          @vault.delete(CHANNEL, ref.server_id, ref.digest)
        end
      end
    end
  end
end
