module Sebas
  module Mcp
    # MCP 协议层骨架（M8.3-WP1）。WP2 在此之上实现 JSON-RPC、类型与校验。
    module Protocol
      # 客户端支持三版；服务端首版只谈两版（Proposal §16-2）。
      SUPPORTED_VERSIONS = %w[2026-07-28 2025-11-25 2025-06-18]

      SERVER_VERSIONS = %w[2026-07-28 2025-11-25]

      LATEST = "2026-07-28"

      def self.known?(version : String) : Bool
        SUPPORTED_VERSIONS.includes?(version)
      end

      # 协商：请求版本在服务端白名单内则原样返回，否则回落到服务端最新版；
      # 是否断开的判定留 WP2（依赖 initialize 完整语义）。
      def self.negotiate(requested : String) : String
        return requested if SERVER_VERSIONS.includes?(requested)

        LATEST
      end
    end
  end
end
