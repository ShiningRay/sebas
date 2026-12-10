require "./token_ref"

module Sebas
  module Mcp
    module Auth
      # 秘密存储端口：生产实现是 vault（src/platform/keys/mcp_token_store.cr），
      # 测试用内存实现。只按 TokenRef 存取，不暴露裸 key。
      abstract class SecretStore
        abstract def get(ref : TokenRef) : String?
        abstract def set(ref : TokenRef, value : String) : Nil
        abstract def delete(ref : TokenRef) : Nil
      end
    end
  end
end
