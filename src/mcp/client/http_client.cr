require "../transport/streamable_http_client"
require "../protocol/frame"
require "../protocol/types"

module Sebas
  module Mcp
    module Client
      # 无状态 Streamable HTTP 客户端骨架（M8.3-WP4 #465；契约 §7.3）。
      #
      # 与 stdio client 的差异：没有常驻进程与 reader fiber，每个请求独立 POST；
      # 取消即放弃本次请求。429 仅对只读方法有界重试，401 直接上抛。
      class HttpClient
        # 只读方法：可安全重试（不产生远端副作用）。
        READ_ONLY_METHODS = {
          "server/discover", "initialize", "ping",
          "tools/list", "resources/list", "prompts/list",
          "resources/templates/list",
        }

        getter transport : Transport::StreamableHttpTransport

        def initialize(@transport : Transport::StreamableHttpTransport, @timeout : Time::Span = 30.seconds)
          @next_id = 0_i64
          @mutex = Mutex.new
        end

        # 发送请求并返回匹配 id 的响应消息。
        def request(method : String, params : JSON::Any? = nil) : Protocol::Message
          id = @mutex.synchronize do
            @next_id += 1
          end
          message = Protocol::Message.new(Protocol::Message::Kind::Request, JSON::Any.new(id), method, params)
          response = @transport.post(message, read_only: read_only?(method))
          match = response.messages.find { |candidate| candidate.id_number == id }
          unless match
            raise Transport::StreamableHttpError.new("响应中缺少 id=#{id} 的消息（method=#{method}）")
          end
          if error = match.error
            raise Transport::StreamableHttpError.new("远端错误 #{error.code}：#{error.message}")
          end
          match
        end

        def call_tool(name : String, arguments : JSON::Any?) : Protocol::Types::CallToolResult
          params = JSON.parse(%({"name":#{name.to_json},"arguments":#{arguments ? arguments.to_json : "{}"}}))
          result = request("tools/call", params).result || JSON::Any.new(nil)
          Protocol::Types::CallToolResult.parse(result)
        end

        def discover : Protocol::Types::DiscoverResult
          result = request("server/discover").result || JSON::Any.new(nil)
          Protocol::Types::DiscoverResult.parse(result)
        end

        def read_only?(method : String) : Bool
          READ_ONLY_METHODS.includes?(method)
        end
      end
    end
  end
end
