require "random/secure"
require "./errors"
require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # 回调 state 一次性绑定 client、resource 与 PKCE verifier；消费即删除。
      class StateRegistry
        record Pending, client_id : String, resource : String, verifier : String

        @states = {} of String => Pending
        @mutex = Mutex.new

        def issue(client_id : String, resource : String, verifier : String) : String
          state = Random::Secure.urlsafe_base64(32)
          @mutex.synchronize { @states[state] = Pending.new(client_id, resource, verifier) }
          state
        end

        def consume(state : String, client_id : String, resource : String) : String
          pending = @mutex.synchronize { @states.delete(state) }
          raise StateError.new("回调 state 无效或已使用") if pending.nil?
          unless pending.client_id == client_id &&
                 TokenRef.normalize(pending.resource) == TokenRef.normalize(resource)
            raise StateError.new("state 与 client/resource 不匹配")
          end
          pending.verifier
        end

        def size : Int32
          @mutex.synchronize { @states.size }
        end
      end
    end
  end
end
