require "./errors"
require "./secret_store"
require "./token_bundle"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # vault 之上的令牌生命周期：写读都复核 issuer/resource 绑定。
      class TokenStore
        def initialize(@store : SecretStore)
        end

        def save(ref : TokenRef, bundle : TokenBundle) : Nil
          bundle.validate_binding!(ref.issuer, ref.resource)
          @store.set(ref, bundle.to_json)
        end

        def load(ref : TokenRef) : TokenBundle?
          raw = @store.get(ref)
          return if raw.nil?
          bundle = begin
            TokenBundle.from_json(raw)
          rescue JSON::ParseException
            raise AuthError.new("vault 中的令牌载荷损坏")
          end
          bundle.validate_binding!(ref.issuer, ref.resource)
          bundle
        end

        def delete(ref : TokenRef) : Nil
          @store.delete(ref)
        end
      end
    end
  end
end
