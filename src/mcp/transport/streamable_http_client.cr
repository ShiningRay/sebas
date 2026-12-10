require "http/client"
require "socket"
require "uri"
require "../../log"
require "../protocol/frame"
require "../protocol/version"

module Sebas
  module Mcp
    module Transport
      # Streamable HTTP 传输层错误（M8.3-WP4 #465）。
      class StreamableHttpError < Exception
      end

      # 护栏拒绝：私网/回环目标、重定向、超限、非法 URL。
      class GuardError < StreamableHttpError
      end

      class HttpStatusError < StreamableHttpError
        getter status : Int32
        getter body : String

        def initialize(@status : Int32, @body : String, message : String? = nil)
          super(message || "HTTP #{@status}")
        end
      end

      # 401：不得回退到无鉴权重试（契约 §7.3）。
      class Unauthorized < HttpStatusError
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

      # 无状态 Streamable HTTP 传输：每请求独立 POST，SSE 响应按事件解析。
      # 不共享可变 client（每请求新建并关闭），避免 fiber 间状态竞争。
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
        @uri : URI
        @host : String

        def initialize(@endpoint : String, @headers : Hash(String, String) = {} of String => String,
                       @allow_private : Bool = false, @timeout : Time::Span = DEFAULT_TIMEOUT)
          uri = URI.parse(@endpoint)
          if !uri.scheme.in?("http", "https") || uri.host.to_s.empty?
            raise GuardError.new("endpoint 必须是 http(s) URL")
          end
          @uri = uri
          @host = uri.host.to_s
        end

        # 发送一条 JSON-RPC 消息。read_only 决定 429 是否可重试。
        def post(message : Protocol::Message, read_only : Bool = false, retries : Int32 = DEFAULT_RETRIES) : Response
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

        private def request_headers(message : Protocol::Message) : HTTP::Headers
          headers = HTTP::Headers.new
          headers["Content-Type"] = "application/json"
          headers["Accept"] = "application/json, text/event-stream"
          headers["MCP-Protocol-Version"] = Protocol::LATEST
          @headers.each { |key, value| headers[key] = value }
          if method = message.method
            headers["Mcp-Method"] = method
            headers["Mcp-Name"] = method
          end
          headers
        end

        private def exchange(payload : String, headers : HTTP::Headers) : Response
          guard_destination!
          client = HTTP::Client.new(@uri)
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
            client.close rescue nil
          end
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

        # 读取响应体，超过上限即拒（不静默截断）。
        private def read_limited(io : IO) : String
          out = IO::Memory.new
          buffer = Bytes.new(8192)
          while (read = io.read(buffer)) > 0
            if out.size + read > MAX_RESPONSE_BYTES
              raise GuardError.new("响应体超限：> #{MAX_RESPONSE_BYTES} 字节")
            end
            out.write(buffer[0, read])
          end
          out.to_s
        end

        # SSE：按空行分事件，data 行拼接后解析为 JSON-RPC 消息。
        private def read_sse(io : IO) : Array(Protocol::Message)
          started = Time.monotonic
          messages = [] of Protocol::Message
          data = [] of String
          total = 0_i64
          while line = io.gets(chomp: true)
            total += line.bytesize + 1
            raise SseLimitError.new("SSE 总字节超限") if total > MAX_RESPONSE_BYTES
            raise SseLimitError.new("SSE 时长超限") if Time.monotonic - started > MAX_SSE_SECONDS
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

        # SSRF 护栏：默认拒绝私网/回环/链路本地目标。
        private def guard_destination! : Nil
          return if @allow_private
          host = @host
          port = @uri.port || (@uri.scheme == "https" ? 443 : 80)
          addresses = begin
            Socket::Addrinfo.resolve(host, port, type: Socket::Type::STREAM)
          rescue ex
            raise GuardError.new("无法解析目标主机 #{host}：#{ex.message}")
          end
          raise GuardError.new("目标主机无解析结果：#{host}") if addresses.empty?
          addresses.each do |address|
            if private_ip?(address.ip_address.address)
              raise GuardError.new("拒绝私网/回环目标：#{address.ip_address.address}")
            end
          end
        end

        private def private_ip?(ip : String) : Bool
          ip.includes?(":") ? private_ipv6?(ip) : private_ipv4?(ip)
        end

        private def private_ipv6?(ip : String) : Bool
          return true if ip == "::1"
          return true if ip.starts_with?("fe80") || ip.starts_with?("fc") || ip.starts_with?("fd")
          ip.starts_with?("::ffff:") && private_ipv4?(ip.sub("::ffff:", ""))
        end

        private def private_ipv4?(ip : String) : Bool
          octets = ip.split('.').map { |part| part.to_i? || -1 }
          return true if octets.size != 4 || octets.any? { |value| value < 0 }
          a = octets[0]
          b = octets[1]
          case a
          when 10, 127, 0 then true
          when 172        then (16..31).includes?(b)
          when 192        then b == 168
          when 169        then b == 254
          when 100        then (64..127).includes?(b)
          else                 false
          end
        end
      end
    end
  end
end
