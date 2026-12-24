require "http/client"
require "json"
require "openssl"
require "socket"
require "uri"
require "../transport/destination_guard"
require "./errors"

module Sebas
  module Mcp
    module Auth
      # M12-WP2 #1017：OAuth metadata / token endpoint 的受护栏 HTTP 请求。
      # 与 MCP transport 共用连接时地址校验，实际 dial 使用通过校验的数值 IP；
      # 禁止 userinfo/fragment/重定向；只读错误不含秘密。
      module GuardedHttp
        extend self

        MAX_BODY_BYTES = 1_048_576

        def get_json(url : String, *, allow_loopback_http_for_tests : Bool = false,
                     test_allowed_addresses : Array(String) = [] of String,
                     timeout : Time::Span = 10.seconds) : JSON::Any
          uri = Transport::DestinationGuard.parse_url(url,
            allow_loopback_http_for_tests: allow_loopback_http_for_tests,
            test_allowed_addresses: test_allowed_addresses)
          body = request(uri, "GET", nil, allow_loopback_http_for_tests, test_allowed_addresses, timeout)
          begin
            JSON.parse(body)
          rescue ex : JSON::ParseException
            raise AuthError.new("metadata 不是合法 JSON：#{ex.message}")
          end
        end

        def post_form_json(url : String, form : String, *, allow_loopback_http_for_tests : Bool = false,
                           test_allowed_addresses : Array(String) = [] of String,
                           timeout : Time::Span = 10.seconds) : JSON::Any
          uri = Transport::DestinationGuard.parse_url(url,
            allow_loopback_http_for_tests: allow_loopback_http_for_tests,
            test_allowed_addresses: test_allowed_addresses)
          body = request(uri, "POST", form, allow_loopback_http_for_tests, test_allowed_addresses, timeout)
          begin
            JSON.parse(body)
          rescue ex : JSON::ParseException
            raise AuthError.new("令牌端点响应不是合法 JSON：#{ex.message}")
          end
        end

        private def request(uri : URI, method : String, form : String?,
                            allow_loopback_http_for_tests : Bool,
                            test_allowed_addresses : Array(String),
                            timeout : Time::Span) : String
          addresses = Transport::DestinationGuard.resolve_dial_addresses(uri,
            allow_loopback_http_for_tests: allow_loopback_http_for_tests,
            test_allowed_addresses: test_allowed_addresses)
          host = uri.host.to_s
          port = uri.port || (uri.scheme == "https" ? 443 : 80)
          path = uri.path
          path = "/" if path.empty?
          query = uri.query
          path = "#{path}?#{query}" if query && !query.empty?
          last_error : Exception? = nil
          addresses.each do |address|
            return exchange(address, host, port, uri.scheme == "https", method, path, form, timeout)
          rescue ex : IO::Error | Socket::Error
            last_error = ex
            next
          end
          raise AuthError.new("metadata/令牌端点连接失败：#{last_error.try(&.message) || "no address"}")
        end

        private def exchange(address : Socket::IPAddress, host : String, port : Int32, tls : Bool,
                             method : String, path : String, form : String?,
                             timeout : Time::Span) : String
          tcp = TCPSocket.new(address.address, port, connect_timeout: timeout)
          tcp.read_timeout = timeout
          io : IO = tcp
          if tls
            context = OpenSSL::SSL::Context::Client.new
            ssl = OpenSSL::SSL::Socket::Client.new(tcp, context, sync_close: true, hostname: host)
            ssl.read_timeout = timeout
            io = ssl
          end
          begin
            client = HTTP::Client.new(io, host, port)
            client.read_timeout = timeout
            client.connect_timeout = timeout
            headers = HTTP::Headers{"Accept" => "application/json"}
            if form
              headers["Content-Type"] = "application/x-www-form-urlencoded"
            end
            result : String? = nil
            client.exec(method, path, headers, form) do |response|
              status = response.status_code
              body = read_limited(response.body_io)
              raise AuthError.new("metadata/令牌端点拒绝：HTTP #{status}") unless (200..299).includes?(status)
              result = body
            end
            result || raise AuthError.new("metadata/令牌端点无响应")
          ensure
            io.close rescue nil
          end
        end

        private def read_limited(io : IO) : String
          out = IO::Memory.new
          buffer = Bytes.new(8192)
          while (read = io.read(buffer)) > 0
            raise AuthError.new("metadata/令牌端点响应超限") if out.size + read > MAX_BODY_BYTES
            out.write(buffer[0, read])
          end
          out.to_s
        end
      end
    end
  end
end
