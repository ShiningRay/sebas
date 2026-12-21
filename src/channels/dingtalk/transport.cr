# 钉钉 Stream 的网络边界：HTTP open 与 WebSocket 会话均可注入，spec 零网络
# 回放帧序列。真实实现不记录 URL/ticket；异常只由适配器记录类名。
require "http/client"
require "http/web_socket"
require "./dingtalk"

module Sebas
  module Channels
    module Dingtalk
      record HttpResult, status : Int32, body : String

      abstract class ApiTransport
        abstract def post_json(url : String, body : Hash(String, ::JSON::Any),
                               timeout_s : Int32) : HttpResult
      end

      class HttpApiTransport < ApiTransport
        def post_json(url : String, body : Hash(String, ::JSON::Any),
                      timeout_s : Int32) : HttpResult
          client = HTTP::Client.new(URI.parse(url))
          client.connect_timeout = timeout_s.seconds
          client.read_timeout = timeout_s.seconds
          client.write_timeout = timeout_s.seconds
          begin
            resp = client.post(url,
              headers: HTTP::Headers{"Content-Type" => "application/json",
                                     "Accept"       => "application/json"},
              body: body.to_json)
            HttpResult.new(resp.status_code, resp.body)
          ensure
            client.close
          end
        end
      end

      # 一个已建连的 WebSocket：receive 阻塞至下一文本帧或连接关闭（nil），
      # send 写一帧，close 幂等中止接收。
      abstract class WsSession
        abstract def receive(timeout : ::Time::Span? = nil) : String?

        # 非阻塞取已到达的下一个帧；无缓冲帧返回 nil（用于停止时的有界 drain）。
        def try_receive : String?
          nil
        end

        abstract def closed? : Bool
        abstract def send(text : String) : Nil
        abstract def close : Nil
      end

      abstract class WsConnector
        abstract def connect(url : String) : WsSession
      end

      class HttpWsSession < WsSession
        @frames = Channel(String).new(64)
        @open = Atomic(Bool).new(true)
        @write_mutex = Mutex.new

        def initialize(url : String)
          @socket = HTTP::WebSocket.new(url)
          @socket.on_message { |message| enqueue(message) }
          @socket.on_close { |_code, _reason| mark_closed }
          spawn(name: "sebas-dingtalk-ws-reader") do
            @socket.run
          rescue
            # 不记录 ex.message：WebSocket 异常可能带含一次性 ticket 的 URL。
          ensure
            mark_closed
          end
        end

        def receive(timeout : ::Time::Span? = nil) : String?
          if timeout
            select
            when message = @frames.receive?
              message
            when timeout(timeout)
              nil
            end
          else
            @frames.receive?
          end
        end

        def try_receive : String?
          select
          when message = @frames.receive?
            message
          else
            nil
          end
        end

        def closed? : Bool
          !@open.get
        end

        def send(text : String) : Nil
          @write_mutex.synchronize { @socket.send(text) }
        end

        def close : Nil
          mark_closed
          begin
            @socket.close
          rescue
            nil
          end
        end

        private def enqueue(message : String) : Nil
          return unless @open.get
          @frames.send(message)
        rescue
          nil
        end

        private def mark_closed : Nil
          return unless @open.swap(false)
          begin
            @frames.close
          rescue
            nil
          end
        end
      end

      class HttpWsConnector < WsConnector
        def connect(url : String) : WsSession
          HttpWsSession.new(url)
        end
      end
    end
  end
end
