require "spec"
require "json"
require "http/server"
require "../../src/mcp/client/http_client"

# Streamable HTTP 传输与客户端骨架（M8.3-WP4 #465）。
private class MockMcpServer
  getter port : Int32
  getter calls : Int32 = 0
  getter rate_limited : Int32 = 0

  def initialize
    @server = HTTP::Server.new do |context|
      handle(context)
    end
    @socket = @server.bind_tcp("127.0.0.1", 0)
    @port = @socket.port
    spawn { @server.listen rescue nil }
  end

  def endpoint(path : String) : String
    "http://127.0.0.1:#{@port}#{path}"
  end

  def close
    @server.close rescue nil
  end

  # ameba:disable Metrics/CyclomaticComplexity — 测试用 mock 的路径分派，分支即语义
  private def handle(context : HTTP::Server::Context)
    request = context.request
    body = request.body.try(&.gets_to_end) || "{}"
    id = JSON.parse(body)["id"]? || JSON::Any.new(1_i64)
    case request.path
    when "/rpc"
      respond(context, id, %({"protocolVersions":["2026-07-28"],"serverInfo":{"name":"mock","version":"1.0"}}))
    when "/echo"
      respond(context, id, %({"echo":{"method":#{request.headers["Mcp-Method"]?.to_json},"version":#{request.headers["MCP-Protocol-Version"]?.to_json}}}))
    when "/sse"
      context.response.content_type = "text/event-stream"
      context.response.print("event: message\ndata: #{%({"jsonrpc":"2.0","id":#{id},"result":{"items":[1]}})}\n\n")
      context.response.print("event: message\ndata: #{%({"jsonrpc":"2.0","id":#{id},"result":{"items":[2]}})}\n\n")
    when "/401"
      context.response.status_code = 401
    when "/429"
      @rate_limited += 1
      if @rate_limited == 1
        context.response.status_code = 429
        context.response.headers["Retry-After"] = "0"
      else
        respond(context, id, %({"protocolVersions":["2026-07-28"]}))
      end
    when "/tool"
      respond(context, id, %({"content":[{"type":"text","text":"hi"}]}))
    when "/429w"
      context.response.status_code = 429
      context.response.headers["Retry-After"] = "0"
    when "/redirect"
      context.response.status_code = 302
      context.response.headers["Location"] = "/rpc"
    when "/huge"
      context.response.print("x" * (4_194_304 + 16))
    else
      context.response.status_code = 404
    end
  end

  private def respond(context, id : JSON::Any, result : String)
    context.response.content_type = "application/json"
    context.response.print(%({"jsonrpc":"2.0","id":#{id},"result":#{result}}))
  end
end

describe Sebas::Mcp::Transport::StreamableHttpTransport do
  it "现代无状态请求带 MCP 版本与 Mcp-Method 头" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/echo"), allow_private: true)
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(7_i64), "server/discover")
      response = transport.post(message, read_only: true)
      response.status.should eq(200)
      result = response.messages.first.result || JSON::Any.new(nil)
      result["echo"]["method"].as_s.should eq("server/discover")
      result["echo"]["version"].as_s.should eq(Sebas::Mcp::Protocol::LATEST)
    ensure
      server.close
    end
  end

  it "SSE 响应按事件解析" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/sse"), allow_private: true)
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(9_i64), "tools/list")
      response = transport.post(message, read_only: true)
      response.messages.size.should eq(2)
      response.messages.compact_map(&.result).map(&.["items"][0].as_i).should eq([1, 2])
    ensure
      server.close
    end
  end

  it "401 直接上抛，不回退无鉴权重试" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/401"), allow_private: true)
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "tools/list")
      expect_raises(Sebas::Mcp::Transport::Unauthorized) do
        transport.post(message, read_only: true)
      end
    ensure
      server.close
    end
  end

  it "429 仅只读调用有界重试，写调用直接失败" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/429"), allow_private: true)
      read = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "tools/list")
      transport.post(read, read_only: true).status.should eq(200)
      server.rate_limited.should eq(2)

      write = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(2_i64), "tools/call",
        JSON.parse(%({"name":"x"})))
      write_transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/429w"), allow_private: true)
      expect_raises(Sebas::Mcp::Transport::RateLimited) do
        write_transport.post(write, read_only: false)
      end
    ensure
      server.close
    end
  end

  it "私网/回环目标被拒" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/rpc"))
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "server/discover")
      expect_raises(Sebas::Mcp::Transport::GuardError) do
        transport.post(message, read_only: true)
      end
    ensure
      server.close
    end
  end

  it "重定向被拒" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/redirect"), allow_private: true)
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "server/discover")
      expect_raises(Sebas::Mcp::Transport::GuardError) do
        transport.post(message, read_only: true)
      end
    ensure
      server.close
    end
  end

  it "超大响应被拒" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/huge"), allow_private: true)
      message = Sebas::Mcp::Protocol::Message.new(
        Sebas::Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "tools/list")
      expect_raises(Sebas::Mcp::Transport::GuardError) do
        transport.post(message, read_only: true)
      end
    ensure
      server.close
    end
  end
end

describe Sebas::Mcp::Client::HttpClient do
  it "发现目录并调用工具（无状态 POST）" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/rpc"), allow_private: true)
      client = Sebas::Mcp::Client::HttpClient.new(transport)
      client.discover.protocol_versions.should contain("2026-07-28")

      tool_transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/tool"), allow_private: true)
      tool_client = Sebas::Mcp::Client::HttpClient.new(tool_transport)
      result = tool_client.call_tool("echo", JSON.parse(%({"text":"hi"})))
      result.render_text(1024).first.should eq("hi")
    ensure
      server.close
    end
  end

  it "只读方法可重试，写方法不重试" do
    server = MockMcpServer.new
    begin
      transport = Sebas::Mcp::Transport::StreamableHttpTransport.new(server.endpoint("/429"), allow_private: true)
      client = Sebas::Mcp::Client::HttpClient.new(transport)
      client.read_only?("tools/list").should be_true
      client.read_only?("tools/call").should be_false
      client.request("tools/list").result.should_not be_nil
    ensure
      server.close
    end
  end
end
