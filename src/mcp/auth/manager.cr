require "./errors"
require "./flow"
require "./token_bundle"
require "./token_ref"
require "./token_store"

module Sebas
  module Mcp
    module Auth
      # 取用令牌：过期即刷新；刷新失败删除坏令牌并上抛（fail-closed，不拿旧令牌重试）。
      class Manager
        def initialize(@store : TokenStore, @flow : Flow)
        end

        def token_for(ref : TokenRef, now : Time = Time.utc) : String
          bundle = @store.load(ref)
          raise AuthError.new("未找到 #{ref} 的授权") if bundle.nil?
          bundle = refresh!(ref, bundle) if bundle.expired?(now)
          bundle.access_token
        end

        def refresh!(ref : TokenRef, bundle : TokenBundle) : TokenBundle
          refreshed = @flow.refresh(bundle)
          @store.save(ref, refreshed)
          refreshed
        rescue error : AuthError
          @store.delete(ref)
          raise error
        end
      end
    end
  end
end
