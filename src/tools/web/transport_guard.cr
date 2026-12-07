require "socket"
require "uri"
require "./config"
require "./ip_literal"

module Sebas
  module Tools
    module Web
      # URL 被拒时抛出。`reason` 是稳定的短码（进日志与失败矩阵），`message`
      # 面向人读；不要只带 message，否则调用方没法按原因分流。
      class GuardError < ::Exception
        getter reason : String

        def initialize(@reason : String, message : String)
          super(message)
        end
      end

      # 一次已通过检查的目标。`addrs` 是**已校验**的地址列表，连接时只用它，
      # 不再解析——这正是防 DNS rebinding 的关键：检查与连接必须落在同一次
      # 解析结果上。
      record Target,
        url : String,
        scheme : String,
        host : String,
        port : Int32,
        path : String,
        addrs : Array(::Socket::IPAddress),
        allowed : Bool do
        def tls? : Bool
          scheme == "https"
        end

        def authority : String
          default_port = tls? ? 443 : 80
          port == default_port ? host : "#{host}:#{port}"
        end
      end

      # 传输守卫（web-search-fetch.md §9.1）。它只做「能不能连」的判断与
      # 连接钉扎，不做 HTTP 请求构造——抓取属 WP2，本卡刻意不越界。
      #
      # 顺序不可颠倒：blocked → 解析 → 校验 → 钉扎。先把 blocked 检查放在
      # 解析之前，是为了让被封禁的 host 连一次 DNS 都不发生（否则封禁本身
      # 变成信息泄露通道）。
      class TransportGuard
        DEFAULT_PORTS = {"http" => 80, "https" => 443}

        # 解析函数可注入：单测不能依赖真实 DNS，否则用例随网络环境漂移。
        alias Resolver = Proc(String, Int32, Array(::Socket::IPAddress))

        getter fetch : FetchConfig

        def initialize(@fetch : FetchConfig, @resolver : Resolver? = nil)
        end

        # 同上，但用块书写：单测里 `TransportGuard.new(fetch) { |h, p| ... }`
        # 比传递显式 Proc 字面量更贴近「这是当前解析结果」的语义。
        def initialize(@fetch : FetchConfig, &@resolver : Resolver)
        end

        # 解析并校验一个模型给的 URL；任何不满足都抛 GuardError。
        def resolve(raw : String) : Target
          uri = parse_uri(raw)
          scheme = uri.scheme.to_s.downcase
          unless DEFAULT_PORTS.has_key?(scheme)
            raise GuardError.new("scheme_not_allowed", "只允许 http/https（got '#{scheme}'）")
          end
          raise GuardError.new("userinfo_not_allowed", "URL 不能包含 userinfo") unless uri.userinfo.nil?

          host = normalize_host(uri.host)
          raise GuardError.new("host_missing", "URL 缺少 host") if host.empty?

          if blocked?(host)
            raise GuardError.new("host_blocked", "host 在 blocked_hosts 中：#{host}")
          end

          port = uri.port || DEFAULT_PORTS[scheme]
          allowed = fetch.allowed_hosts.includes?(host)
          addrs = resolve_addrs(host, port)
          raise GuardError.new("resolve_failed", "host 无可用地址：#{host}") if addrs.empty?

          # 无论是否在 allowlist 内都要逐条判定：allowlist 只放宽「私网可用」，
          # 不放宽「地址必须可解析且合法」。
          addrs.each do |addr|
            literal = IpLiteral.parse(addr.address)
            if literal.nil?
              raise GuardError.new("address_unparsable", "解析结果不是合法 IP：#{addr.address}")
            end
            if IpLiteral.private?(literal) && !allowed
              raise GuardError.new("address_private",
                "host #{host} 解析到私网/保留地址 #{addr.address}（未在 allowed_hosts）")
            end
          end

          Target.new(
            url: raw,
            scheme: scheme,
            host: host,
            port: port,
            path: request_path(uri),
            addrs: addrs,
            allowed: allowed
          )
        end

        # 重定向逐跳复检：新 URL 走完整的 `resolve`，再单独检查跳数。
        # 不复用上一跳的判定结果——`allowed_hosts` 是按 host 精确匹配的，
        # 换了 host 就必须重新判定。
        def redirect!(target : Target, location : String, hops : Int32) : Target
          if hops > fetch.max_redirects
            raise GuardError.new("too_many_redirects",
              "重定向超过 max_redirects=#{fetch.max_redirects}")
          end

          next_target = resolve(absolute_location(target, location))
          if target.tls? && !next_target.tls?
            raise GuardError.new("scheme_downgrade",
              "拒绝从 https 降级到 http：#{next_target.url}")
          end
          next_target
        end

        # 连接到已校验的地址并完成 TLS 握手，返回可用于 HTTP 层的 IO。
        # 调用方不得再让 HTTP::Client 自行解析域名。
        def connect(target : Target, connect_timeout : Time::Span = 5.seconds) : IO
          addr = target.addrs.first
          tcp = ::TCPSocket.new(addr.address, addr.port, connect_timeout: connect_timeout)
          return tcp unless target.tls?

          context = ::OpenSSL::SSL::Context::Client.new
          begin
            # SNI 与证书校验用逻辑域名，而非 IP：钉扎的是连接，不是身份。
            ::OpenSSL::SSL::Socket::Client.new(tcp, context: context, sync_close: true,
              hostname: target.host)
          rescue ex
            tcp.close rescue nil
            raise GuardError.new("tls_failed", "TLS 握手失败（#{target.host}）：#{ex.message}")
          end
        end

        private def parse_uri(raw : String) : URI
          uri = URI.parse(raw.strip)
          raise GuardError.new("invalid_url", "不是合法 URL：#{raw}") if uri.scheme.nil?
          uri
        rescue URI::Error
          raise GuardError.new("invalid_url", "不是合法 URL：#{raw}")
        end

        # 小写化并去掉 IPv6 的方括号与尾随点。`URI.parse` 已剥括号，
        # 但手写 URL 与重定向的 Location 头会带，故统一再来一遍。
        private def normalize_host(raw : String?) : String
          return "" if raw.nil?

          host = raw.strip.downcase
          host = host[1...-1] if host.starts_with?('[') && host.ends_with?(']')
          host = host.rchop('.') if host.ends_with?('.')
          host
        end

        private def blocked?(host : String) : Bool
          fetch.blocked_hosts.any? { |entry| entry.strip.downcase == host }
        end

        private def resolve_addrs(host : String, port : Int32) : Array(::Socket::IPAddress)
          if resolver = @resolver
            return resolver.call(host, port)
          end

          ::Socket::Addrinfo.resolve(host, port, type: ::Socket::Type::STREAM).map(&.ip_address)
        rescue ex : ::Socket::Error
          raise GuardError.new("resolve_failed", "DNS 解析失败（#{host}）：#{ex.message}")
        end

        private def request_path(uri : URI) : String
          path = uri.path
          path = "/" if path.empty?
          query = uri.query
          query.nil? || query.empty? ? path : "#{path}?#{query}"
        end

        # Location 可以是相对路径：按 RFC 3986 与上一跳拼接后再走完整检查。
        private def absolute_location(target : Target, location : String) : String
          candidate_uri = URI.parse(location)
          return location if candidate_uri.scheme

          URI.parse(target.url).resolve(candidate_uri).to_s
        rescue URI::Error
          raise GuardError.new("invalid_redirect", "重定向目标不是合法 URL：#{location}")
        end
      end
    end
  end
end
