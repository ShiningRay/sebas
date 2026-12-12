require "spec"
require "http"
require "json"
require "../../src/channels/slack/web_api"

# Slack Web API 出站（M8.1-WP5 #141）：请求头/表单、429 Retry-After 重试一次、
# 错误码转 SlackApiError、每渠道 1 msg/s 限流。
module Sebas
  class SlackMockApiServer
    getter requests = [] of {String, String}
    getter bodies = [] of String

    @server : HTTP::Server
    @mutex = Mutex.new

    def initialize
      @responses = [] of {Int32, HTTP::Headers, String}
      @server = HTTP::Server.new do |context|
        path = context.request.path
        body = context.request.body.try(&.gets_to_end) || ""
        @mutex.synchronize do
          @requests << {path, context.request.headers["Authorization"]? || ""}
          @bodies << body
        end
        status, headers, payload = @mutex.synchronize { @responses.shift? || {200, HTTP::Headers.new, %({"ok":true,"ts":"1.0"})} }
        context.response.status_code = status
        headers.each { |key, value| context.response.headers[key] = value }
        context.response.print payload
      end
      @port = @server.bind_tcp("127.0.0.1", 0).port
      spawn do
        @server.listen
      rescue
      end
    end

    getter port : Int32

    def enqueue(status : Int32, payload : String, headers : HTTP::Headers = HTTP::Headers.new) : Nil
      @mutex.synchronize { @responses << {status, headers, payload} }
    end

    def url : String
      "http://127.0.0.1:#{@port}"
    end

    def close : Nil
      @server.close
    end

    @responses : Array({Int32, HTTP::Headers, String})
  end

  describe "Channels::Slack::SlackWebApi" do
    it "post_message 带 Bearer 头与 channel/text 表单" do
      server = SlackMockApiServer.new
      begin
        api = Channels::Slack::SlackWebApi.new("acc", "xoxb-test", server.url)
        api.post_message("C1", "hello").should eq("1.0")
        path, auth = server.requests.first
        path.should eq("/chat.postMessage")
        auth.should eq("Bearer xoxb-test")
        server.bodies.first.should contain("channel=C1")
        server.bodies.first.should contain("text=hello")
      ensure
        server.close
      end
    end

    it "429 按 Retry-After 重试一次后成功" do
      server = SlackMockApiServer.new
      begin
        server.enqueue(429, %({"ok":false,"error":"ratelimited"}),
          HTTP::Headers{"Retry-After" => "0"})
        api = Channels::Slack::SlackWebApi.new("acc", "xoxb-test", server.url)
        api.post_message("C1", "retry me").should eq("1.0")
        server.requests.size.should eq(2)
      ensure
        server.close
      end
    end

    it "ok=false 抛 SlackApiError 并带 error 码" do
      server = SlackMockApiServer.new
      begin
        server.enqueue(200, %({"ok":false,"error":"channel_not_found"}))
        api = Channels::Slack::SlackWebApi.new("acc", "xoxb-test", server.url)
        error = expect_raises(Channels::Slack::SlackApiError) { api.post_message("C1", "x") }
        error.code.should eq("channel_not_found")
      ensure
        server.close
      end
    end

    it "同渠道连续发送按 1 msg/s 节流" do
      server = SlackMockApiServer.new
      begin
        api = Channels::Slack::SlackWebApi.new("acc", "xoxb-test", server.url)
        started = Time.instant
        api.post_message("C1", "one")
        api.post_message("C1", "two")
        (Time.instant - started).should be >= 900.milliseconds
      ensure
        server.close
      end
    end
  end
end
