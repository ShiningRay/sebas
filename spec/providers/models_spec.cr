# spec-external-ok: 只连接 127.0.0.1 上的桩服务，不发外网请求
require "spec"
require "http/server"
require "socket"
require "json"
require "uri"
require "../../src/providers/models"
require "../../src/providers/transport"

module Sebas
  # 模型清单桩服务：固定状态码/响应体，记录请求 path 与 headers 供断言。
  def self.start_models_server(status : Int32 = 200, body : String = "{}",
                               headers_seen : Array(HTTP::Headers)? = nil,
                               path_seen : Array(String)? = nil) : {Socket::IPAddress, HTTP::Server}
    server = HTTP::Server.new do |context|
      path_seen.try &.push(context.request.path)
      headers_seen.try &.push(context.request.headers)
      context.response.status_code = status
      context.response.content_type = "application/json"
      context.response.print body
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    {address, server}
  end
end

describe Sebas::Providers::Models do
  it "openai wire：GET <base_url>/models 带 Bearer 头，解析 data[].id 与 owned_by" do
    seen = [] of HTTP::Headers
    paths = [] of String
    address, server = Sebas.start_models_server(
      body: %({"data":[{"id":"gpt-4o","owned_by":"openai"},{"id":"gpt-4o-mini"}]}),
      headers_seen: seen, path_seen: paths)
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}/v1", "openai", "test-key")
      ok = result.as(Sebas::Providers::Models::Ok)
      ok.models.map(&.id).should eq(["gpt-4o", "gpt-4o-mini"])
      ok.models[0].owned_by.should eq("openai")
      ok.models[1].owned_by.should be_nil
      paths.should eq(["/v1/models"])
      seen[0]["Authorization"].should eq("Bearer test-key")
    ensure
      server.close
    end
  end

  it "anthropic wire：x-api-key + anthropic-version 头" do
    seen = [] of HTTP::Headers
    address, server = Sebas.start_models_server(
      body: %({"data":[{"id":"claude-sonnet-4-5","owned_by":"anthropic"}]}),
      headers_seen: seen)
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}/v1", "anthropic", "sk-ant")
      result.as(Sebas::Providers::Models::Ok).models.map(&.id).should eq(["claude-sonnet-4-5"])
      seen[0]["x-api-key"].should eq("sk-ant")
      seen[0]["anthropic-version"].should eq("2023-06-01")
      seen[0]["Authorization"]?.should be_nil
    ensure
      server.close
    end
  end

  it "401 → unauthorized，不产出清单" do
    address, server = Sebas.start_models_server(status: 401, body: %({"error":{"message":"bad key"}}))
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}", "openai", "bad")
      failure = result.as(Sebas::Providers::Models::Failure)
      failure.code.should eq("unauthorized")
      failure.message.should contain("401")
    ensure
      server.close
    end
  end

  it "404 → unsupported" do
    address, server = Sebas.start_models_server(status: 404)
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}", "openai", nil)
      result.as(Sebas::Providers::Models::Failure).code.should eq("unsupported")
    ensure
      server.close
    end
  end

  it "非 JSON 响应 → unreachable" do
    address, server = Sebas.start_models_server(body: "not json at all")
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}", "openai", nil)
      result.as(Sebas::Providers::Models::Failure).code.should eq("unreachable")
    ensure
      server.close
    end
  end

  it "缺 data 数组 → unreachable，不以空清单冒充成功" do
    address, server = Sebas.start_models_server(body: %({"object":"list"}))
    begin
      result = Sebas::Providers::Models.fetch?("http://127.0.0.1:#{address.port}", "openai", nil)
      result.as(Sebas::Providers::Models::Failure).code.should eq("unreachable")
    ensure
      server.close
    end
  end

  it "未知协议 → unsupported（不发起请求）" do
    result = Sebas::Providers::Models.fetch?("https://api.example.com/v1", "weird", nil)
    result.as(Sebas::Providers::Models::Failure).code.should eq("unsupported")
  end

  it "远程明文 http 拒绝发凭据（unreachable，含 allow_insecure 提示）" do
    result = Sebas::Providers::Models.fetch?("http://api.example.com/v1", "openai", "key")
    failure = result.as(Sebas::Providers::Models::Failure)
    failure.code.should eq("unreachable")
    failure.message.should contain("refusing to send api_key")
  end
end

describe Sebas::Providers::Transport do
  it "https 放行" do
    Sebas::Providers::Transport.guard(URI.parse("https://api.example.com/v1"), false).should be_nil
  end

  it "环回 http 与 IPv6 环回放行" do
    Sebas::Providers::Transport.guard(URI.parse("http://127.0.0.1:8080/v1"), false).should be_nil
    Sebas::Providers::Transport.guard(URI.parse("http://localhost:8080/v1"), false).should be_nil
    Sebas::Providers::Transport.guard(URI.parse("http://[::1]:8080/v1"), false).should be_nil
  end

  it "远程明文 http 默认拒绝，allow_insecure_http: true 显式放行" do
    Sebas::Providers::Transport.guard(URI.parse("http://api.example.com/v1"), false).to_s
      .should contain("refusing to send api_key")
    Sebas::Providers::Transport.guard(URI.parse("http://api.example.com/v1"), true).should be_nil
  end

  it "缺 host 时 fail-closed" do
    Sebas::Providers::Transport.guard(URI.parse("http:///v1"), false).should eq("provider base_url missing host")
  end
end
