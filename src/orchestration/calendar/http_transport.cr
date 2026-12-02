require "http/client"
require "http/headers"
require "uri"

# 外部日历/TODO 适配器共享 HTTP 传输抽象（M6.2，供 CalDAV / Google Calendar /
# Microsoft Graph 适配器复用）：生产走 LiveHttpTransport，spec 注入录制回放桩。
module Sebas
  module Orchestration
    module Calendar
      # HTTP 响应轻量值对象（供录制回放与真实 HTTP 传输共用）
      record HttpResponse,
        status_code : Int32,
        headers : Hash(String, String) = {} of String => String,
        body : String = "" do
        def header(name : String) : String?
          target = name.downcase
          headers.each do |key, val|
            return val if key.downcase == target
          end
          nil
        end
      end

      # 可注入 HTTP 传输抽象：生产走 LiveHttpTransport，spec 注入录制回放桩
      abstract class HttpTransport
        abstract def request(method : String, url : String,
                             headers : Hash(String, String), body : String? = nil) : HttpResponse
      end

      # 生产 HTTP 传输（Crystal stdlib HTTP::Client，支持标准 REST 与 WebDAV 方法）
      class LiveHttpTransport < HttpTransport
        def initialize(@connect_timeout : Time::Span = 10.seconds,
                       @read_timeout : Time::Span = 30.seconds)
        end

        def request(method : String, url : String,
                    headers : Hash(String, String), body : String? = nil) : HttpResponse
          uri = ::URI.parse(url)
          ::HTTP::Client.new(uri) do |client|
            client.connect_timeout = @connect_timeout
            client.read_timeout = @read_timeout
            req_headers = ::HTTP::Headers.new
            headers.each { |key, val| req_headers[key] = val }
            response = client.exec(method, uri.request_target, headers: req_headers, body: body)
            resp_headers = Hash(String, String).new
            response.headers.each { |key, values| resp_headers[key.downcase] = values.join(", ") }
            HttpResponse.new(response.status_code, resp_headers, response.body)
          end
        end
      end
    end
  end
end
