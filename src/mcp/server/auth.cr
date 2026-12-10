require "digest/sha256"
require "./principal"

module Sebas
  module Mcp
    module Server
      # 独立鉴权（契约 §9.1）：`/mcp` 不复用 Admin token。令牌按 SHA-256
      # 定长摘要做常量时间比较，避免长度/前缀侧信道；未知令牌一律 nil。
      class TokenAuth
        @digests : Hash(String, Principal)

        def initialize(tokens : Hash(String, Principal))
          @digests = tokens.reduce({} of String => Principal) do |acc, (token, principal)|
            raise ArgumentError.new("MCP token 不能为空") if token.empty?
            acc[digest(token)] = principal
            acc
          end
        end

        def self.from_principals_json(raw : String) : TokenAuth
          new(Server.parse_principals(raw))
        end

        # 返回 nil 表示凭据缺失或未知（HTTP 401）。
        def authenticate(header : String?) : Principal?
          return if header.nil?
          prefix = "Bearer "
          return unless header.starts_with?(prefix)
          token = header[prefix.size..]
          return if token.empty?
          @digests[digest(token)]?
        end

        def size : Int32
          @digests.size
        end

        private def digest(token : String) : String
          Digest::SHA256.hexdigest(token)
        end
      end
    end
  end
end
