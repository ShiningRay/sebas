require "spec"
require "http/server"
require "../../../src/platform/update/fetcher"

# 更新源客户端（M13-WP2 #1142，self-update.md §6）：桩是真 HTTP::Server 绑环回，
# 连接走注入 opener——「URL 判定为 https 公网形态」与「实际连到本机端口」同时
# 成立，重定向/限额/截断路径不依赖真外网。
class UpdateHttpStub
  @fiber : Fiber

  def initialize(routes : Hash(String, {Int32, Hash(String, String), String}))
    @server = HTTP::Server.new do |context|
      status, headers, body = routes[context.request.path]? || {404, {} of String => String, "missing"}
      context.response.status_code = status
      headers.each { |k, v| context.response.headers[k] = v }
      context.response.print(body)
    end
    @address = @server.bind_tcp("127.0.0.1", 0)
    @fiber = spawn { @server.listen }
    while !@server.listening?
      Fiber.yield
    end
  end

  def port : Int32
    @address.port
  end

  def opener : Sebas::Platform::Update::Fetcher::Opener
    port = @address.port
    ->(_uri : URI) : IO { TCPSocket.new("127.0.0.1", port) }
  end

  def stop : Nil
    @server.close
  end
end

def update_fetcher(stub : UpdateHttpStub) : Sebas::Platform::Update::Fetcher
  Sebas::Platform::Update::Fetcher.new(opener: stub.opener)
end

# 只进不出的桩：写请求记入内存（不回放）、读返回预置垃圾字节（走 HTTP 解析失败的
# 兜底翻译路径）。
class UpdateJunkIO < IO
  getter request : IO::Memory = IO::Memory.new

  def initialize(@junk : Bytes)
    @pos = 0
    super()
  end

  def read(slice : Bytes) : Int32
    return 0 if @pos >= @junk.size
    n = Math.min(slice.size, @junk.size - @pos)
    slice[0, n].copy_from(@junk[@pos, n])
    @pos += n
    n
  end

  def write(slice : Bytes) : Nil
    @request.write(slice)
  end
end

module Sebas
  module Platform
    module Update
      describe Fetcher do
        it "returns the body of a 200 https response" do
          stub = UpdateHttpStub.new({"/x" => {200, {} of String => String, "hello"}})
          begin
            result = update_fetcher(stub).get("https://asset.example.test/x", 1024)
            String.new(result.body).should eq("hello")
          ensure
            stub.stop
          end
        end

        it "rejects non-https URLs before connecting" do
          fetcher = Fetcher.new(opener: ->(_uri : URI) { raise "must not connect" })
          expect_raises(UpdateError, "insecure_scheme") do
            fetcher.get("http://asset.example.test/x", 1024)
          end
        end

        it "rejects URLs without host" do
          fetcher = Fetcher.new(opener: ->(_uri : URI) { raise "must not connect" })
          expect_raises(UpdateError, "invalid_url") do
            fetcher.get("https:///nohost", 1024)
          end
        end

        it "follows redirects within the limit and lands on the final body" do
          stub = UpdateHttpStub.new({
            "/a" => {302, {"Location" => "https://asset.example.test/b"}, ""},
            "/b" => {302, {"Location" => "/c"}, ""},
            "/c" => {200, {} of String => String, "final"},
          })
          begin
            result = update_fetcher(stub).get("https://asset.example.test/a", 1024)
            String.new(result.body).should eq("final")
            result.final_url.should eq("https://asset.example.test/c")
          ensure
            stub.stop
          end
        end

        it "rejects more than five redirects" do
          routes = {} of String => {Int32, Hash(String, String), String}
          7.times do |i|
            routes["/hop#{i}"] = {302, {"Location" => "/hop#{i + 1}"}, ""}
          end
          routes["/hop7"] = {200, {} of String => String, "never"}
          stub = UpdateHttpStub.new(routes)
          begin
            expect_raises(UpdateError, "too_many_redirects") do
              update_fetcher(stub).get("https://asset.example.test/hop0", 1024)
            end
          ensure
            stub.stop
          end
        end

        it "rejects a redirect that downgrades to http" do
          stub = UpdateHttpStub.new({
            "/a" => {302, {"Location" => "http://asset.example.test/b"}, ""},
            "/b" => {200, {} of String => String, "insecure"},
          })
          begin
            expect_raises(UpdateError, "redirect_downgrade") do
              update_fetcher(stub).get("https://asset.example.test/a", 1024)
            end
          ensure
            stub.stop
          end
        end

        it "fails (not truncates) when the body exceeds max_bytes" do
          stub = UpdateHttpStub.new({"/big" => {200, {} of String => String, "x" * 5000}})
          begin
            expect_raises(UpdateError, "response_too_large") do
              update_fetcher(stub).get("https://asset.example.test/big", 1024)
            end
          ensure
            stub.stop
          end
        end

        it "detects a truncated download against Content-Length" do
          stub = UpdateHttpStub.new({"/t" => {200, {"Content-Length" => "100"}, "only-50-bytes"}})
          begin
            expect_raises(UpdateError, "truncated_download") do
              update_fetcher(stub).get("https://asset.example.test/t", 1024)
            end
          ensure
            stub.stop
          end
        end

        it "enforces the total deadline while the response header trickles in" do
          # 慢滴响应头：每 20ms 一个字节、永不结束——单次读超时永不触发，只有逐读
          # 核对 deadline 才能在总时长内以 timeout 收口。
          server = TCPServer.new("127.0.0.1", 0)
          port = server.local_address.port
          spawn do
            client = server.accept
            begin
              client << "HTTP/1.1 200 OK\r\n"
              loop do
                client << "X"
                client.flush
                sleep 20.milliseconds
              end
            rescue IO::Error
              # 对端超时断开属预期（写端收到 EPIPE），桩在 ensure 收尾
            ensure
              client.close
            end
          end
          fetcher = Fetcher.new(opener: ->(_uri : URI) : IO { TCPSocket.new("127.0.0.1", port) })
          started = Time.instant
          begin
            expect_raises(UpdateError, "timeout") do
              fetcher.get("https://asset.example.test/slow", 1024, deadline: 150.milliseconds)
            end
            (Time.instant - started).should be < 5.seconds
          ensure
            server.close
          end
        end

        it "wraps an unparsable response as transport_error instead of leaking a raw exception" do
          io = UpdateJunkIO.new("not http\r\n\r\n".to_slice)
          junk = Fetcher.new(opener: ->(_uri : URI) : IO { io })
          expect_raises(UpdateError, "transport_error") do
            junk.get("https://asset.example.test/junk", 1024)
          end
          io.request.to_s.should start_with("GET /junk HTTP/1.1")
        end

        it "surfaces non-200 statuses as http_status" do
          stub = UpdateHttpStub.new({"/missing" => {404, {} of String => String, "nope"}})
          begin
            expect_raises(UpdateError, "http_status") do
              update_fetcher(stub).get("https://asset.example.test/missing", 1024)
            end
          ensure
            stub.stop
          end
        end
      end
    end
  end
end
