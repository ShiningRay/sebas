require "uri"
require "socket"

module Sebas
  module Platform
    module Config
      # M12-WP1 #1016：mcp.servers 的静态校验常量与纯函数。
      #
      # 这里只做静态检查，不解析 DNS、不发起网络连接；连接时 DNS/IP 护栏由
      # WP2 transport 对每次实际 dial 的地址执行。生产配置没有 allow_private
      # 旁路；环回/私网测试例外只能由 spec 的 Manager/transport factory 注入。
      module McpClientValidation
        extend self

        TRANSPORTS    = %w[stdio streamable-http]
        TOOL_POLICIES = %w[default-deny]

        COMMON_FIELDS     = %w[enabled transport timeout_ms max_concurrent_calls max_response_bytes tool_policy]
        STDIO_ONLY_FIELDS = %w[command args cwd env idle_timeout_ms]
        HTTP_ONLY_FIELDS  = %w[url auth]
        STDIO_FIELDS      = COMMON_FIELDS + STDIO_ONLY_FIELDS
        HTTP_FIELDS       = COMMON_FIELDS + HTTP_ONLY_FIELDS
        ALL_FIELDS        = (COMMON_FIELDS + STDIO_ONLY_FIELDS + HTTP_ONLY_FIELDS).uniq
        AUTH_FIELDS       = %w[mode client_id scopes token_ref]

        # 与既有 `Mcp::Transport::StdioTransport::ENV_WHITELIST` 对齐（#456 实现）；
        # 显式 env 只能在该闭集内覆盖非秘密平台变量，不得继承整个宿主 ENV。
        STDIO_ENV_WHITELIST = %w[
          PATH HOME USERPROFILE TMPDIR TMP TEMP SystemRoot windir PATHEXT
          COMSPEC LANG LC_ALL LC_CTYPE XDG_CONFIG_HOME
        ]

        IPV4_BLOCKED = [
          {0x00000000_i64, 8},  # 0.0.0.0/8
          {0x0a000000_i64, 8},  # 10.0.0.0/8
          {0x64400000_i64, 10}, # 100.64.0.0/10
          {0x7f000000_i64, 8},  # 127.0.0.0/8
          {0xa9fe0000_i64, 16}, # 169.254.0.0/16
          {0xac100000_i64, 12}, # 172.16.0.0/12
          {0xc0000000_i64, 24}, # 192.0.0.0/24
          {0xc0000200_i64, 24}, # 192.0.2.0/24
          {0xc0586300_i64, 24}, # 192.88.99.0/24
          {0xc0a80000_i64, 16}, # 192.168.0.0/16
          {0xc6120000_i64, 15}, # 198.18.0.0/15
          {0xc6336400_i64, 24}, # 198.51.100.0/24
          {0xcb007100_i64, 24}, # 203.0.113.0/24
          {0xe0000000_i64, 4},  # 224.0.0.0/4 multicast
          {0xf0000000_i64, 4},  # 240.0.0.0/4 reserved
        ]

        IPV6_BLOCKED = [
          {0x00000000000000000000000000000000_u128, 128}, # ::
          {0x00000000000000000000000000000001_u128, 128}, # ::1
          {0xfc000000000000000000000000000000_u128, 7},   # fc00::/7 ULA
          {0xfe800000000000000000000000000000_u128, 10},  # fe80::/10 link-local
          {0xfec00000000000000000000000000000_u128, 10},  # fec0::/10 site-local
          {0xff000000000000000000000000000000_u128, 8},   # ff00::/8 multicast
          {0x20010db8000000000000000000000000_u128, 32},  # 2001:db8::/32 documentation
          {0x01000000000000000000000000000000_u128, 64},  # 100::/64 discard
          {0x20010002000000000000000000000000_u128, 48},  # 2001:2::/48 benchmarking
          {0x20010010000000000000000000000000_u128, 28},  # 2001:10::/28 ORCHID
          {0x20010020000000000000000000000000_u128, 28},  # 2001:20::/28 ORCHIDv2
          {0x20010000000000000000000000000000_u128, 32},  # 2001::/32 Teredo
        ]

        # 静态 URL 校验（不访问网络）：仅 HTTPS、禁止 userinfo/fragment、host 必填、
        # 拒绝回环/私网/链路本地/保留地址字面量；域名交由连接时 DNS/IP 护栏检查。
        def url_error(value : String) : String?
          return "url 不能为空" if value.strip.empty?
          return "url 不能包含空白或控制字符" if value.matches?(/[\s\x00-\x1f\x7f]/)
          parsed = parse_uri(value)
          return parsed if parsed.is_a?(String)
          validate_uri(parsed)
        end

        private def parse_uri(value : String) : URI | String
          URI.parse(value)
        rescue ex : URI::Error
          "url 无法解析：#{ex.message}"
        end

        private def validate_uri(uri : URI) : String?
          scheme = uri.scheme.try(&.downcase)
          return "url 仅允许 HTTPS（got scheme #{scheme.inspect}）" unless scheme == "https"
          return "url 禁止 userinfo" if uri.userinfo || uri.user || uri.password
          return "url 禁止 fragment" if uri.fragment
          if port = uri.port
            return "url 端口非法：#{port}" unless (1..65535).covers?(port)
          end
          host = uri.host
          return "url 必须包含 host" if host.nil? || host.strip.empty?
          url_host_error(host)
        end

        private def url_host_error(host : String) : String?
          host_l = host.downcase
          bare_host = host_l.rstrip('.')
          if bare_host == "localhost" || bare_host.ends_with?(".localhost")
            return "url 禁止回环/私网地址：#{host}"
          end
          ip_text = host
          if ip_text.starts_with?('[') && ip_text.ends_with?(']')
            ip_text = ip_text[1...-1]
          end
          return "url 禁止 IPv6 zone id" if ip_text.includes?('%')
          return unless ip_literal_like?(ip_text)
          return "url host IP 非法：#{host}" unless Socket::IPAddress.valid?(ip_text)
          if blocked_ip_text?(ip_text)
            "url 禁止回环/私网/链路本地/保留地址：#{host}"
          end
        end

        private def ip_literal_like?(host : String) : Bool
          host.includes?(':') || host.matches?(/\A[0-9.]+\z/) || host.matches?(/\A0x[0-9a-f]+\z/i)
        end

        private def blocked_ip_text?(text : String) : Bool
          if octets = parse_ipv4_fields(text)
            blocked_ipv4?(octets)
          elsif fields = parse_ipv6_fields(text)
            blocked_ipv6?(fields)
          else
            true
          end
        end

        private def parse_ipv4_fields(text : String) : Array(Int32)?
          parts = text.split('.')
          return unless parts.size == 4
          octets = [] of Int32
          parts.each do |part|
            return if part.empty? || part.size > 3 || !part.matches?(/\A\d+\z/)
            value = part.to_i?
            return if value.nil? || value > 255
            octets << value
          end
          octets
        end

        private def parse_ipv6_fields(text : String) : Array(Int32)?
          normalized = normalize_ipv6_text(text)
          return unless normalized
          normalized.includes?("::") ? parse_ipv6_compressed(normalized) : parse_ipv6_full(normalized)
        end

        private def normalize_ipv6_text(text : String) : String?
          return text unless text.includes?('.')
          idx = text.rindex(':')
          return unless idx
          v4 = parse_ipv4_fields(text[(idx + 1)..])
          return unless v4
          hi = ((v4[0] << 8) | v4[1]).to_s(16)
          lo = ((v4[2] << 8) | v4[3]).to_s(16)
          "#{text[0...idx + 1]}#{hi}:#{lo}"
        end

        private def parse_ipv6_compressed(text : String) : Array(Int32)?
          left_text, right_text = text.split("::", 2)
          left = left_text.empty? ? [] of String : left_text.split(':')
          right = right_text.empty? ? [] of String : right_text.split(':')
          return if left.size + right.size > 8
          left_vals = left.map { |part| parse_hex16(part) }
          right_vals = right.map { |part| parse_hex16(part) }
          return if left_vals.any?(Nil) || right_vals.any?(Nil)
          values = [] of Int32
          left_vals.each { |value| values << value if value }
          (8 - left_vals.size - right_vals.size).times { values << 0 }
          right_vals.each { |value| values << value if value }
          values
        end

        private def parse_ipv6_full(text : String) : Array(Int32)?
          parts = text.split(':')
          return unless parts.size == 8
          fields = parts.map { |part| parse_hex16(part) }
          return if fields.any?(Nil)
          fields.compact_map { |value| value }
        end

        private def parse_hex16(part : String) : Int32?
          return if part.empty? || part.size > 4
          return unless part.matches?(/\A[0-9a-fA-F]+\z/)
          part.to_i?(16)
        end

        private def blocked_ipv4?(o : Array(Int32)) : Bool
          ip = (o[0].to_i64 << 24) | (o[1].to_i64 << 16) | (o[2].to_i64 << 8) | o[3].to_i64
          IPV4_BLOCKED.any? { |net, bits| (ip >> (32 - bits)) == (net >> (32 - bits)) }
        end

        private def blocked_ipv6?(f : Array(Int32)) : Bool
          ip = 0_u128
          f.each { |value| ip = (ip << 16) | value.to_u128 }
          return true if IPV6_BLOCKED.any? { |net, bits| (ip >> (128 - bits)) == (net >> (128 - bits)) }
          if f[0, 5].all?(&.zero?) && (f[5] == 0 || f[5] == 0xffff)
            return blocked_ipv4?(embedded_v4(f))
          end
          if f[0] == 0x0064 && f[1] == 0xff9b && f[2, 4].all?(&.zero?)
            return blocked_ipv4?(embedded_v4(f))
          end
          false
        end

        private def embedded_v4(f : Array(Int32)) : Array(Int32)
          [(f[6] >> 8) & 0xff, f[6] & 0xff, (f[7] >> 8) & 0xff, f[7] & 0xff]
        end
      end
    end
  end
end
