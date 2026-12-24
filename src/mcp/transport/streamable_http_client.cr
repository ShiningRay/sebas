require "http/client"
require "socket"
require "uri"
require "openssl"
require "../../log"
require "../protocol/frame"
require "../protocol/version"
require "./destination_guard"

module Sebas
  module Mcp
    module Transport
      # 401：不得回退到无鉴权重试（契约 §7.3）。
      class Unauthorized < StreamableHttpError
        getter status : Int32
        getter body : String

        def initialize(@status : Int32, @body : String, message : String? = nil)
          super(message || "HTTP #{@status}")
        end
      end

      # HTTP 状态错误（非 401/429/3xx）。
      class HttpStatusError < StreamableHttpError
        getter status : Int32
        getter body : String

        def initialize(@status : Int32, @body : String, message : String? = nil)
          super(message || "HTTP #{@status}")
        end
      end

      # 429：仅只读调用可有界重试，重试间隔优先取 Retry-After。
      class RateLimited < HttpStatusError
        getter retry_after : Time::Span?

        def initialize(@status : Int32, @body : String, @retry_after : Time::Span?)
          super(@status, @body, "HTTP 429")
        end
      end

      # SSE/响应体有界性违规。
      class SseLimitError < StreamableHttpError
      end

      # 无状态 Streamable HTTP 传输（M8.3-WP4 #465；M12-WP2 #1017 补连接时护栏）：
      # 每请求独立 TCP/TLS 连接与 HTTP::Client；每次建连重新解析并校验目标地址，
      # 实际 dial 使用通过校验的数值 IP（保留 Host 与 TLS SNI），拒绝重定向与
      # userinfo/fragment；响应体与 SSE 读取同时受配置值和本层硬上限约束。
      class StreamableHttpTransport
        MAX_REQUEST_BYTES   = 1_048_576
        MAX_RESPONSE_BYTES  = 4_194_304
        MAX_SSE_EVENT_BYTES = 1_048_576
        MAX_SSE_EVENTS      =      1000
        MAX_SSE_SECONDS     = 120.seconds
        DEFAULT_TIMEOUT     = 30.seconds
        DEFAULT_RETRIES     = 2

        record Response, status : Int32, body : String, messages : Array(Protocol::Message)

        getter endpoint : String
        getter last_dial_address : String?
        getter timeout : Time::Span

        @uri : URI
        @host : String
        @port : Int32
        @stopped = false
        @active_ios = [] of IO
        @active_mutex = Mutex.new

        def initialize(@endpoint : String, @headers : Hash(String, String) = {} of String => String,
                       @allow_private : Bool = false, @timeout : Time::Span = DEFAULT_TIMEOUT,
                       *, @test_allowed_addresses : Array(String) = [] of String,
                       @max_response_bytes : Int64 = MAX_RESPONSE_BYTES.to_i64,
                       @dns_resolver : Proc(String, Int32, Array(String))? = nil,
                       @token_provider : Proc(String)? = nil)
          @uri = begin
            URI.parse(@endpoint)
          rescue ex : URI::Error
            raise GuardError.new("endpoint 不是合法 URL：#{ex.message}")
          end
          scheme = @uri.scheme.try(&.downcase)
          unless scheme == "https" || scheme == "http"
            raise GuardError.new("endpoint 必须是 http(s) URL")
          end
          host = @uri.host.to_s
          raise GuardError.new("endpoint 缺少 host") if host.empty?
          @host = host
          @port = @uri.port || (scheme == "https" ? 443 : 80)
        end

        # 发送一条 JSON-RPC 消息。read_only 决定 429 是否可重试。
        def post(message : Protocol::Message, read_only : Bool = false, retries : Int32 = DEFAULT_RETRIES) : Response
          raise GuardError.new("transport stopped") if @stopped
          payload = message.to_json_object.to_json
          if payload.bytesize > MAX_REQUEST_BYTES
            raise GuardError.new("请求体超限：#{payload.bytesize} > #{MAX_REQUEST_BYTES}")
          end
          headers = request_headers(message)
          attempt = 0
          loop do
            attempt += 1
            begin
              return exchange(payload, headers)
            rescue ex : RateLimited
              raise ex unless read_only && attempt <= retries
              Log.debug { "429 只读重试 #{attempt}/#{retries}（#{message.method}）" }
              sleep(ex.retry_after || (attempt.seconds))
            end
          end
        end

        # 终止在途请求：关闭所有活跃连接（drain 超时/停止时调用）。
        def stop : Nil
          @stopped = true
          ios = @active_mutex.synchronize { @active_ios.dup }
          ios.each do |io|
            io.close rescue nil
          end
        end

        def stopped? : Bool
          @stopped
        end

        private def request_headers(message : Protocol::Message) : HTTP::Headers
          headers = HTTP::Headers.new
          headers["Content-Type"] = "application/json"
          headers["Accept"] = "application/json, text/event-stream"
          headers["MCP-Protocol-Version"] = Protocol::LATEST
          @headers.each { |key, value| headers[key] = value }
          if provider = @token_provider
            token = provider.call
            headers["Authorization"] = "Bearer #{token}"
          end
          if method = message.method
            headers["Mcp-Method"] = method
            headers["Mcp-Name"] = method
          end
          headers
        end

        private def exchange(payload : String, headers : HTTP::Headers) : Response
          uri = DestinationGuard.parse_url(@endpoint,
            allow_loopback_http_for_tests: @allow_private,
            test_allowed_addresses: @test_allowed_addresses)
          addresses = DestinationGuard.resolve_dial_addresses(uri,
            allow_loopback_http_for_tests: @allow_private,
            test_allowed_addresses: @test_allowed_addresses,
            resolver: @dns_resolver)
          last_error : Exception? = nil
          addresses.each do |address|
            return exchange_with_address(address, payload, headers)
          rescue ex : IO::Error | Socket::Error
            last_error = ex
            next
          end
          raise StreamableHttpError.new("transport error: #{last_error.try(&.message) || "no address"}")
        end

        private def exchange_with_address(address : Socket::IPAddress, payload : String,
                                          headers : HTTP::Headers) : Response
          tcp = TCPSocket.new(address.address, @port, connect_timeout: @timeout)
          tcp.read_timeout = @timeout
          io : IO = tcp
          if @uri.scheme == "https"
            context = OpenSSL::SSL::Context::Client.new
            ssl = OpenSSL::SSL::Socket::Client.new(tcp, context, sync_close: true, hostname: @host)
            ssl.read_timeout = @timeout
            io = ssl
          end
          @last_dial_address = address.address
          track_io(io)
          client = HTTP::Client.new(io, @host, @port)
          client.read_timeout = @timeout
          client.connect_timeout = @timeout
          begin
            client.exec("POST", request_path, headers, payload) do |response|
              status = response.status_code
              body_io = response.body_io
              case status
              when 401 then raise Unauthorized.new(status, read_limited(body_io))
              when 429
                retry_after = parse_retry_after(response.headers["Retry-After"]?)
                raise RateLimited.new(status, read_limited(body_io), retry_after)
              when 300..399
                raise GuardError.new("拒绝跟随重定向：HTTP #{status}")
              end
              unless (200..299).includes?(status)
                raise HttpStatusError.new(status, read_limited(body_io))
              end
              if sse?(response.headers["Content-Type"]?)
                Response.new(status, "", read_sse(body_io))
              else
                body = read_limited(body_io)
                messages = [] of Protocol::Message
                messages << parse_message(body) unless body.strip.empty?
                Response.new(status, body, messages)
              end
            end
          ensure
            untrack_io(io)
            io.close rescue nil
          end
        end

        private def track_io(io : IO) : Nil
          @active_mutex.synchronize { @active_ios << io }
        end

        private def untrack_io(io : IO) : Nil
          @active_mutex.synchronize { @active_ios.delete(io) }
        end

        private def request_path : String
          path = @uri.path
          path = "/" if path.empty?
          query = @uri.query
          query && !query.empty? ? "#{path}?#{query}" : path
        end

        private def sse?(content_type : String?) : Bool
          content_type.try(&.includes?("text/event-stream")) || false
        end

        private def parse_retry_after(value : String?) : Time::Span?
          raw = value.try(&.strip)
          return if raw.nil?
          raw.to_i?.try(&.seconds)
        end

        private def effective_max_response_bytes : Int64
          hard = MAX_RESPONSE_BYTES.to_i64
          @max_response_bytes > hard ? hard : @max_response_bytes
        end

        # 读取响应体，超过上限即拒（不静默截断）。
        private def read_limited(io : IO) : String
          limit = effective_max_response_bytes
          out = IO::Memory.new
          buffer = Bytes.new(8192)
          while (read = io.read(buffer)) > 0
            if out.size + read > limit
              raise GuardError.new("响应体超限：> #{limit} 字节")
            end
            out.write(buffer[0, read])
          end
          out.to_s
        end

        # SSE：按空行分事件，data 行拼接后解析为 JSON-RPC 消息。
        private def read_sse(io : IO) : Array(Protocol::Message)
          limit = effective_max_response_bytes
          started = Time.instant
          messages = [] of Protocol::Message
          data = [] of String
          total = 0_i64
          while line = io.gets(chomp: true)
            total += line.bytesize + 1
            raise SseLimitError.new("SSE 总字节超限") if total > limit
            raise SseLimitError.new("SSE 时长超限") if Time.instant - started > MAX_SSE_SECONDS
            if line.empty?
              messages << parse_event(data) unless data.empty?
              data.clear
              raise SseLimitError.new("SSE 事件数超限") if messages.size > MAX_SSE_EVENTS
            elsif line.starts_with?("data:")
              payload = line.byte_slice(5).strip
              data << payload
              if data.sum(&.bytesize) > MAX_SSE_EVENT_BYTES
                raise SseLimitError.new("SSE 单事件超限")
              end
            end
          end
          messages << parse_event(data) unless data.empty?
          messages
        end

        private def parse_event(data : Array(String)) : Protocol::Message
          parse_message(data.join("\n"))
        rescue ex : Protocol::Error
          raise StreamableHttpError.new("SSE 事件不是合法 JSON-RPC：#{ex.message}")
        end

        private def parse_message(body : String) : Protocol::Message
          Protocol.parse_frame(body)
        rescue ex : Protocol::Error
          raise StreamableHttpError.new("响应不是合法 JSON-RPC：#{ex.message}")
        end
      end
    end
  end
end
