require "http"
require "openssl"
require "./codes"

module Sebas
  module Platform
    module Update
      # 更新源精简 HTTPS 客户端（self-update.md §6，M13-WP2）：
      # - 仅 HTTPS；重定向 ≤ MAX_REDIRECTS 且不得降级到 HTTP（逐跳重校验）；
      # - 限额是硬失败不是截断：读满 max_bytes 仍未见 EOF → response_too_large；
      #   Content-Length 与实际读到的不符 → truncated_download（截断下载不落半成品）；
      # - 连接超时 / 读超时 / 总时长 deadline 三层有界；
      # - 连接层抽象为可注入 Opener（同 tools/web Fetcher 口径）：spec 用真
      #   TCPServer 桩 + 注入 opener 连环回，生产走 TCPSocket + TLS（SNI 用逻辑域名）。
      # 不做 SSRF 判定：发布源是固定 GitHub 或显式注入的 URL，不是用户输入面；
      # URL 校验只管 scheme 与 host 非空。
      class Fetcher
        alias Opener = Proc(URI, IO)

        MAX_REDIRECTS     = 5
        REDIRECT_STATUSES = {301, 302, 303, 307, 308}

        getter opener : Opener?
        getter connect_timeout : Time::Span
        getter read_timeout : Time::Span

        def initialize(@opener : Opener? = nil,
                       @connect_timeout : Time::Span = 10.seconds,
                       @read_timeout : Time::Span = 30.seconds,
                       @user_agent : String = "sebas-update")
        end

        record Result, status : Int32, body : Bytes, final_url : String, content_type : String?

        # 取回完整响应体；任何限额/协议/传输失败抛 UpdateError（StageCode）。
        def get(url : String, max_bytes : Int32, deadline : Time::Span = 10.minutes) : Result
          deadline_at = Time.instant + deadline
          uri = parse(url)
          hops = 0
          loop do
            io = open(uri)
            outcome = nil
            begin
              write_request(io, uri)
              ::HTTP::Client::Response.from_io(io) do |response|
                location = response.headers["Location"]?
                if location && REDIRECT_STATUSES.includes?(response.status_code)
                  outcome = {response.status_code, nil, location}
                else
                  body = read_body(response, io, max_bytes, deadline_at)
                  outcome = {response.status_code, body, nil}
                end
              end
            rescue ex
              raise translate(ex)
            ensure
              io.close rescue nil
            end

            status, body, location = outcome || raise UpdateError.new(StageCode::TRANSPORT_ERROR, "no response")
            if location
              hops += 1
              if hops > MAX_REDIRECTS
                raise UpdateError.new(StageCode::TOO_MANY_REDIRECTS,
                  "more than #{MAX_REDIRECTS} redirects")
              end
              uri = redirect_target(uri, location)
              next
            end
            payload = body || raise UpdateError.new(StageCode::TRANSPORT_ERROR, "empty response")
            unless status == 200
              raise UpdateError.new(StageCode::HTTP_STATUS, "HTTP #{status} from #{redact(uri)}")
            end
            return Result.new(status, payload, uri.to_s, nil)
          end
        end

        private def parse(raw : String) : URI
          uri = URI.parse(raw)
          raise UpdateError.new(StageCode::INVALID_URL, "URL has no host") if uri.host.to_s.strip.empty?
          unless uri.scheme == "https"
            raise UpdateError.new(StageCode::INSECURE_SCHEME, "only https URLs are allowed (got #{uri.scheme.inspect})")
          end
          uri
        rescue URI::Error
          raise UpdateError.new(StageCode::INVALID_URL, "malformed URL")
        end

        private def redirect_target(current : URI, location : String) : URI
          raise UpdateError.new(StageCode::INVALID_URL, "redirect Location is blank") if location.strip.empty?
          next_uri = URI.parse(current.resolve(location).to_s)
          # 逐跳重校验：降级到 http（或任何非 https scheme）一律拒绝。
          unless next_uri.scheme == "https"
            raise UpdateError.new(StageCode::REDIRECT_DOWNGRADE,
              "redirect would downgrade to #{next_uri.scheme.inspect}")
          end
          raise UpdateError.new(StageCode::INVALID_URL, "redirect target has no host") if next_uri.host.to_s.strip.empty?
          next_uri
        rescue URI::Error
          raise UpdateError.new(StageCode::INVALID_URL, "malformed redirect Location")
        end

        private def open(uri : URI) : IO
          io = if opener = @opener
                 opener.call(uri)
               else
                 connect(uri)
               end
          apply_read_timeout(io)
          io
        rescue ex : UpdateError
          raise ex
        rescue ex
          raise translate(ex)
        end

        private def connect(uri : URI) : IO
          host = uri.host || raise UpdateError.new(StageCode::INVALID_URL, "URL has no host")
          port = uri.port || 443
          tcp = ::TCPSocket.new(host, port, connect_timeout: @connect_timeout)
          tcp.read_timeout = @read_timeout
          context = ::OpenSSL::SSL::Context::Client.new
          ::OpenSSL::SSL::Socket::Client.new(tcp, context: context, sync_close: true, hostname: host)
        rescue ex
          raise UpdateError.new(StageCode::TRANSPORT_ERROR, "connect failed: #{ex.class.name}")
        end

        # 读超时只对套接字可设；TLS 套接字在 connect 里已对底层 tcp 设过。
        # 非套接字 IO（桩）不设，deadline 仍兜底。
        private def apply_read_timeout(io : IO) : Nil
          io.read_timeout = @read_timeout if io.is_a?(::Socket)
        end

        private def write_request(io : IO, uri : URI) : Nil
          path = uri.request_target
          io << "GET " << (path.empty? ? "/" : path) << " HTTP/1.1\r\n"
          io << "Host: " << host_header(uri) << "\r\n"
          io << "User-Agent: " << @user_agent << "\r\n"
          io << "Accept: */*\r\n"
          io << "Connection: close\r\n\r\n"
          io.flush
        end

        private def host_header(uri : URI) : String
          host = uri.host || raise UpdateError.new(StageCode::INVALID_URL, "URL has no host")
          (uri.port && uri.port != 443) ? "#{host}:#{uri.port}" : host
        end

        # 读体：有 Content-Length / Transfer-Encoding 时 Crystal 把响应体包成
        # body_io；两者都缺（Connection: close 裸响应）直接读到 EOF。两条路径
        # 都按 max_bytes 硬限额（不截断成半成品），并与 Content-Length 对账。
        private def read_body(response : ::HTTP::Client::Response, io : IO, max_bytes : Int32,
                              deadline_at : Time::Instant) : Bytes
          source = response.body_io? || io
          declared = response.headers["Content-Length"]?.try(&.to_i?)
          buffer = Bytes.new(max_bytes + 1)
          read = 0
          while read < buffer.size
            raise UpdateError.new(StageCode::TIMEOUT, "total deadline exceeded") if Time.instant > deadline_at
            chunk = source.read(buffer[read, buffer.size - read])
            break if chunk.zero?
            read += chunk
          end
          if read > max_bytes
            raise UpdateError.new(StageCode::RESPONSE_TOO_LARGE,
              "response exceeds #{max_bytes} bytes")
          end
          if declared && read < declared
            raise UpdateError.new(StageCode::TRUNCATED_DOWNLOAD,
              "response truncated: got #{read} of #{declared} bytes")
          end
          buffer[0, read]
        end

        private def translate(ex : Exception) : Exception
          case ex
          when UpdateError           then ex
          when ::IO::TimeoutError    then UpdateError.new(StageCode::TIMEOUT, "read timed out")
          when ::OpenSSL::SSL::Error then UpdateError.new(StageCode::TRANSPORT_ERROR, "TLS error")
          when ::Socket::Error, ::IO::Error
            UpdateError.new(StageCode::TRANSPORT_ERROR, "transport error: #{ex.class.name}")
          else ex
          end
        end

        # 日志/错误里只保留 scheme+host，不带路径与查询（可能含 token 类参数）。
        private def redact(uri : URI) : String
          "#{uri.scheme}://#{uri.host}"
        end
      end
    end
  end
end
