require "socket"
require "uri"

module Sebas
  module Mcp
    module Transport
      # Streamable HTTP 传输层错误（M8.3-WP4 #465；护栏在 destination_guard 共用）。
      class StreamableHttpError < Exception
      end

      # 护栏拒绝：私网/回环目标、重定向、超限、非法 URL。
      class GuardError < StreamableHttpError
      end

      # M12-WP2 #1017：MCP Client 出站目标的连接时护栏（与 WP1 Loader 静态
      # 校验分层）。静态 URL 规则 + 每次建连重新解析 DNS 并逐地址检查；
      # 实际 dial 使用通过校验的数值 IP，避免 DNS rebinding 把连接换到私网。
      # 生产不允许私网/回环；测试例外只能由 spec factory 显式注入，且仍只允许
      # 环回或明确授权的测试地址，不放宽 userinfo/fragment/重定向/TLS 规则。
      module DestinationGuard
        extend self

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
          {0xfc000000000000000000000000000000_u128, 7},   # fc00::/7
          {0xfe800000000000000000000000000000_u128, 10},  # fe80::/10
          {0xfec00000000000000000000000000000_u128, 10},  # fec0::/10
          {0xff000000000000000000000000000000_u128, 8},   # ff00::/8
          {0x20010db8000000000000000000000000_u128, 32},  # 2001:db8::/32
          {0x01000000000000000000000000000000_u128, 64},  # 100::/64
          {0x20010002000000000000000000000000_u128, 48},  # 2001:2::/48
          {0x20010010000000000000000000000000_u128, 28},  # 2001:10::/28
          {0x20010020000000000000000000000000_u128, 28},  # 2001:20::/28
          {0x20010000000000000000000000000000_u128, 32},  # 2001::/32
          {0x20020000000000000000000000000000_u128, 16},  # 2002::/16 (6to4)
          {0x0064ff9b000100000000000000000000_u128, 48},  # 64:ff9b:1::/48
          {0x3fff0000000000000000000000000000_u128, 20},  # 3fff::/20 (documentation)
          {0x5f000000000000000000000000000000_u128, 16},  # 5f00::/16
        ]

        # 解析 URL 并做静态检查；不访问网络。
        # ameba:disable Metrics/CyclomaticComplexity — 静态 URL/IP 规则逐项 fail-closed
        def parse_url(endpoint : String, allow_loopback_http_for_tests : Bool = false,
                      test_allowed_addresses : Array(String) = [] of String) : URI
          uri = begin
            URI.parse(endpoint)
          rescue ex : URI::Error
            raise GuardError.new("endpoint 不是合法 URL：#{ex.message}")
          end
          scheme = uri.scheme.try(&.downcase)
          unless scheme == "https" || scheme == "http"
            raise GuardError.new("endpoint 必须是 http(s) URL")
          end
          raise GuardError.new("endpoint 禁止 userinfo") if uri.userinfo || uri.user || uri.password
          raise GuardError.new("endpoint 禁止 fragment") if uri.fragment
          if port = uri.port
            raise GuardError.new("endpoint 端口非法：#{port}") unless (1..65535).covers?(port)
          end
          host = uri.host
          raise GuardError.new("endpoint 缺少 host") if host.nil? || host.strip.empty?
          host_l = host.downcase
          ip_text = host
          if ip_text.starts_with?('[') && ip_text.ends_with?(']')
            ip_text = ip_text[1...-1]
          end
          loopback_host = host_l == "localhost" || host_l == "localhost." ||
                          host_l.ends_with?(".localhost") ||
                          (Socket::IPAddress.valid?(ip_text) && loopback_ip?(ip_text))
          if scheme == "http"
            unless allow_loopback_http_for_tests && loopback_host
              raise GuardError.new("endpoint 仅允许 HTTPS")
            end
          end
          if ip_text.includes?('%')
            raise GuardError.new("endpoint 禁止 IPv6 zone id")
          end
          if ip_literal_like?(ip_text)
            raise GuardError.new("endpoint host IP 非法：#{host}") unless Socket::IPAddress.valid?(ip_text)
            if blocked_ip?(ip_text) && !test_allowed_addresses.includes?(ip_text)
              unless allow_loopback_http_for_tests && loopback_ip?(ip_text)
                raise GuardError.new("拒绝私网/回环/链路本地/保留地址：#{host}")
              end
            end
          elsif loopback_host && !allow_loopback_http_for_tests
            raise GuardError.new("拒绝回环目标：#{host}")
          end
          uri
        end

        # 连接时解析并校验全部地址，返回通过校验的数值 IP；实际 dial 只用该 IP。
        def resolve_dial_address(uri : URI, allow_loopback_http_for_tests : Bool = false,
                                 test_allowed_addresses : Array(String) = [] of String,
                                 resolver : Proc(String, Int32, Array(String))? = nil) : Socket::IPAddress
          resolve_dial_addresses(uri, allow_loopback_http_for_tests, test_allowed_addresses, resolver).first ||
            raise GuardError.new("目标主机无可用地址：#{uri.host}")
        end

        # 返回全部通过校验的地址（连接时可逐个尝试；任一解析结果被拒绝即
        # fail-closed，避免混合公网/私网解析结果被 DNS rebinding 利用）。
        def resolve_dial_addresses(uri : URI, allow_loopback_http_for_tests : Bool = false,
                                   test_allowed_addresses : Array(String) = [] of String,
                                   resolver : Proc(String, Int32, Array(String))? = nil) : Array(Socket::IPAddress)
          host = uri.host.to_s
          port = uri.port || (uri.scheme == "https" ? 443 : 80)
          raw_addresses = if r = resolver
                            r.call(host, port)
                          else
                            begin
                              Socket::Addrinfo.resolve(host, port, type: Socket::Type::STREAM).map(&.ip_address.address)
                            rescue ex
                              raise GuardError.new("无法解析目标主机 #{host}：#{ex.message}")
                            end
                          end
          raise GuardError.new("目标主机无解析结果：#{host}") if raw_addresses.empty?
          selected = [] of Socket::IPAddress
          raw_addresses.each do |raw|
            ip_text = raw.strip
            unless Socket::IPAddress.valid?(ip_text)
              raise GuardError.new("解析结果不是合法 IP：#{ip_text}")
            end
            allowed = address_allowed?(ip_text, allow_loopback_http_for_tests, test_allowed_addresses)
            unless allowed
              raise GuardError.new("拒绝私网/回环/链路本地/保留目标：#{ip_text}")
            end
            selected << Socket::IPAddress.new(ip_text, port)
          end
          raise GuardError.new("目标主机无可用地址：#{host}") if selected.empty?
          selected
        end

        def address_allowed?(ip_text : String, allow_loopback_http_for_tests : Bool,
                             test_allowed_addresses : Array(String)) : Bool
          return true if test_allowed_addresses.includes?(ip_text)
          return true unless blocked_ip?(ip_text)
          allow_loopback_http_for_tests && loopback_ip?(ip_text)
        end

        def loopback_ip?(ip_text : String) : Bool
          if ip_text.includes?(':')
            fields = parse_ipv6_fields(ip_text)
            return false unless fields
            fields[0, 7].all?(&.zero?) && fields[7] == 1
          else
            octets = parse_ipv4_fields(ip_text)
            return false unless octets
            octets[0] == 127
          end
        end

        def blocked_ip?(ip_text : String) : Bool
          if octets = parse_ipv4_fields(ip_text)
            blocked_ipv4?(octets)
          elsif fields = parse_ipv6_fields(ip_text)
            blocked_ipv6?(fields)
          else
            true
          end
        end

        private def ip_literal_like?(host : String) : Bool
          host.includes?(':') || host.matches?(/\A[0-9.]+\z/) || host.matches?(/\A0x[0-9a-f]+\z/i)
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
