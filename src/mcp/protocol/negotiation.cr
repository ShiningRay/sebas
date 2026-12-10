require "./errors"
require "./types"
require "./version"

module Sebas
  module Mcp
    module Protocol
      # 版本协商。协议层统一裁决，transport 不自行猜测版本（Proposal §4.2）。
      module Negotiation
        # 旧客户端请求 2025-06-18 时，服务端按 fixture 口径回落到 2025-11-25。
        LEGACY_COMPAT = {"2025-06-18" => "2025-11-25"}

        # 服务端：`initialize` 请求版本 → 响应版本。
        # 未知版本不静默降级，直接返回结构化错误。
        def self.server_version(requested : String) : String
          return requested if SERVER_VERSIONS.includes?(requested)

          compat = LEGACY_COMPAT[requested]?
          return compat if compat

          raise Protocol.unsupported_version(requested)
        end

        # 服务端：`server/discover` 返回的版本列表（只列服务端支持的版本）。
        def self.server_versions : Array(String)
          SERVER_VERSIONS.dup
        end

        # 客户端：现代 server 的 discover 结果里挑一个本地也支持的版本。
        # 优先最新的共同版本；没有交集时返回 nil，由调用方回退 `initialize`。
        def self.client_pick(server_versions : Array(String)) : String?
          SUPPORTED_VERSIONS.each do |candidate|
            return candidate if server_versions.includes?(candidate)
          end
          nil
        end

        # 客户端：`initialize` 的 result.protocolVersion 必须在本地支持范围内。
        def self.client_accept(version : String) : String
          return version if SUPPORTED_VERSIONS.includes?(version)

          raise Protocol.unsupported_version(version)
        end

        # 客户端：先 discover，不支持再退 initialize 的两段式判据。
        def self.modern?(server_versions : Array(String)) : Bool
          server_versions.any? { |version| SUPPORTED_VERSIONS.includes?(version) }
        end
      end
    end
  end
end
