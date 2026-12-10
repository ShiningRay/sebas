require "digest/sha256"
require "random/secure"

module Sebas
  module Mcp
    module Auth
      # RFC 7636 S256：verifier 43 字符（32 字节 urlsafe base64 去填充）。
      module Pkce
        def self.verifier : String
          Random::Secure.urlsafe_base64(32)
        end

        def self.challenge(verifier : String) : String
          Digest::SHA256.base64digest(verifier).tr("+/", "-_").chomp("=")
        end
      end
    end
  end
end
