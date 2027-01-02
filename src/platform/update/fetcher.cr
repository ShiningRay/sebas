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
      # - 连接超时 / 读超时 / 总时长 deadline 三层有界：deadline 由 DeadlineIO 在每次
      #   read/write 前核对单调时钟（覆盖慢滴响应头、重定向各跳与非套接字 IO），
      #   套接字单次读超时取 min(read_timeout, 剩余总时长)；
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

        record Result, status : Int32, body : Bytes, final_url : String

        # 取回完整响应体；任何限额/协议/传输/超时失败一律抛 UpdateError（StageCode）。
        def get(url : String, max_bytes : Int32, deadline : Time::Span = 10.minutes) : Result
          deadline_at = Time.instant + deadline
          uri = parse(url)
          hops = 0
          loop do
            io = open(uri, deadline_at)
            begin
              write_request(io, uri)
              # 块形式：响应体留给 read_body 按 max_bytes 流式限额（非块形式会把
              # 响应体整体读入）。块恰被调用一次，三个变量在此之后均已赋值。
              status = 0
              body = Bytes.empty
              redirect_to = nil
              ::HTTP::Client::Response.from_io(io) do |response|
                location = response.headers["Location"]?
                if location && REDIRECT_STATUSES.includes?(response.status_code)
                  redirect_to = location
                else
                  status = response.status_code
                  body = read_body(response, io, max_bytes)
                end
              end
              if redirect_to
                hops += 1
                if hops > MAX_REDIRECTS
                  raise UpdateError.new(StageCode::TOO_MANY_REDIRECTS,
                    "more than #{MAX_REDIRECTS} redirects")
                end
                uri = redirect_target(uri, redirect_to)
                next
              end
              unless status == 200
                raise UpdateError.new(StageCode::HTTP_STATUS, "HTTP #{status} from #{redact(uri)}")
              end
              return Result.new(status, body, uri.to_s)
            rescue ex
              raise translate(ex)
            ensure
              io.close rescue nil
            end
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

        private def open(uri : URI, deadline_at : Time::Instant) : IO
          raise UpdateError.new(StageCode::TIMEOUT, "total deadline exceeded") if Time.instant > deadline_at
          io = if opener = @opener
                 opener.call(uri)
               else
                 connect(uri, deadline_at)
               end
          apply_read_timeout(io, deadline_at)
          DeadlineIO.new(io, deadline_at)
        rescue ex
          raise translate(ex)
        end

        private def connect(uri : URI, deadline_at : Time::Instant) : IO
          host = uri.host || raise UpdateError.new(StageCode::INVALID_URL, "URL has no host")
          port = uri.port || 443
          tcp = ::TCPSocket.new(host, port, connect_timeout: bounded(@connect_timeout, deadline_at))
          tcp.read_timeout = bounded(@read_timeout, deadline_at)
          context = ::OpenSSL::SSL::Context::Client.new
          ::OpenSSL::SSL::Socket::Client.new(tcp, context: context, sync_close: true, hostname: host)
        rescue ex : UpdateError
          raise ex
        rescue ex
          raise UpdateError.new(StageCode::TRANSPORT_ERROR, "connect failed: #{ex.class.name}")
        end

        # 读超时只对套接字可设（TLS 套接字在 connect 里对底层 tcp 设过）；非套接字
        # IO（桩）不设，由 DeadlineIO 逐读核对兜底。
        private def apply_read_timeout(io : IO, deadline_at : Time::Instant) : Nil
          io.read_timeout = bounded(@read_timeout, deadline_at) if io.is_a?(::Socket)
        end

        # 单次阻塞上限不超过剩余总时长（下限 1ms，避免零超时）。
        private def bounded(limit : Time::Span, deadline_at : Time::Instant) : Time::Span
          remaining = deadline_at - Time.instant
          remaining = 1.millisecond if remaining < 1.millisecond
          remaining < limit ? remaining : limit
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
        # 都按 max_bytes 硬限额（不截断成半成品），并与 Content-Length 对账；
        # 总时长由底层 DeadlineIO 逐读核对。
        private def read_body(response : ::HTTP::Client::Response, io : IO, max_bytes : Int32) : Bytes
          source = response.body_io? || io
          declared = response.headers["Content-Length"]?.try(&.to_i?)
          buffer = Bytes.new(max_bytes + 1)
          read = 0
          while read < buffer.size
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

        # 异常翻译边界：get 的契约是任何失败都以带拒绝码的 UpdateError 出去。
        # 未识别的异常（HTTP 响应解析错误等）同样包成 transport_error 并保留原
        # 异常类名——监督器按 code 记账，不该被裸异常穿透。
        private def translate(ex : Exception) : Exception
          case ex
          when UpdateError           then ex
          when ::IO::TimeoutError    then UpdateError.new(StageCode::TIMEOUT, "read timed out")
          when ::OpenSSL::SSL::Error then UpdateError.new(StageCode::TRANSPORT_ERROR, "TLS error")
          when ::Socket::Error, ::IO::Error
            UpdateError.new(StageCode::TRANSPORT_ERROR, "transport error: #{ex.class.name}")
          else
            UpdateError.new(StageCode::TRANSPORT_ERROR, "unexpected #{ex.class.name}: #{ex.message}")
          end
        end

        # 日志/错误里只保留 scheme+host，不带路径与查询（可能含 token 类参数）。
        private def redact(uri : URI) : String
          "#{uri.scheme}://#{uri.host}"
        end

        # 总时长 deadline 的逐次读写守卫：套接字 read_timeout 只约束单次阻塞读，
        # 逐字节慢滴的响应头可无限拖长总时长；这里在每次 read/write 前核对单调
        # 时钟，超时直接抛 TIMEOUT（UpdateError，经 translate 原样透传）。
        private class DeadlineIO < IO
          def initialize(@io : IO, @deadline_at : Time::Instant)
            super()
          end

          def read(slice : Bytes) : Int32
            check_deadline
            @io.read(slice)
          end

          def write(slice : Bytes) : Nil
            check_deadline
            @io.write(slice)
          end

          def close
            @io.close
          end

          def closed? : Bool
            @io.closed?
          end

          def flush
            @io.flush
          end

          private def check_deadline : Nil
            if Time.instant > @deadline_at
              raise UpdateError.new(StageCode::TIMEOUT, "total deadline exceeded")
            end
          end
        end
      end
    end
  end
end
