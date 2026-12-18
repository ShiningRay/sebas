require "spec"
require "uri"
require "../../../src/orchestration/calendar/oauth_token_provider"

# 录制回放桩：记录每次请求，按序返回预设响应；failure 置位时抛异常模拟网络故障。
# 不触网——OAuth 端点行为（2xx / 400 invalid_grant / 5xx / 畸形响应）全部回放。
class OAuthFakeTransport < ::Sebas::Orchestration::Calendar::HttpTransport
  record Sent, method : String, url : String, headers : Hash(String, String), body : String?

  getter sent = [] of Sent
  property responses = [] of ::Sebas::Orchestration::Calendar::HttpResponse
  property failure : Exception? = nil

  def initialize
    @responses = [] of ::Sebas::Orchestration::Calendar::HttpResponse
  end

  def initialize(*responses : ::Sebas::Orchestration::Calendar::HttpResponse)
    @responses = responses.to_a
  end

  def request(method : String, url : String, headers : Hash(String, String), body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    @sent << Sent.new(method, url, headers, body)
    if failure = @failure
      raise failure
    end
    @responses.shift? || raise "OAuthFakeTransport 没有预设响应"
  end

  def form : URI::Params
    URI::Params.parse(sent.last.body.to_s)
  end
end

# 可拨动的时钟：刷新器按它判断缓存是否过期
class OAuthSpecClock
  property now : Time

  def initialize(@now : Time = Time.utc(2026, 12, 18, 8, 0, 0))
  end

  def tick(seconds : Int32) : Nil
    @now += seconds.seconds
  end

  def to_proc : -> Time
    -> { now }
  end
end

private def oauth_response(status : Int32, body : String)
  ::Sebas::Orchestration::Calendar::HttpResponse.new(status, {} of String => String, body)
end

private def oauth_provider(transport : OAuthFakeTransport, clock : OAuthSpecClock,
                           token_url : String = "https://oauth.example.test/token", scope : String? = nil)
  ::Sebas::Orchestration::Calendar::OAuthRefreshTokenProvider.new(
    token_url, "client-id-1", "client-secret-1", "refresh-token-1",
    scope: scope, transport: transport, clock: clock.to_proc
  )
end

private def ok_body(token : String, expires : Int32?) : String
  expires ? %({"access_token": "#{token}", "expires_in": #{expires}, "token_type": "Bearer"}) : %({"access_token": "#{token}", "token_type": "Bearer"})
end

describe "OAuth refresh_token 刷新器（只读镜像连接器的 token_provider）" do
  it "首次取 token 走刷新端点：表单编码携带刷新三件套与可选 scope" do
    transport = OAuthFakeTransport.new(oauth_response(200, ok_body("ya29-first", 3600)))
    provider = oauth_provider(transport, OAuthSpecClock.new, scope: "calendar.readonly")

    provider.token.should eq("ya29-first")
    transport.sent.size.should eq(1)
    request = transport.sent.first
    request.method.should eq("POST")
    request.url.should eq("https://oauth.example.test/token")
    request.headers["Content-Type"].should eq("application/x-www-form-urlencoded")
    form = transport.form
    form["grant_type"].should eq("refresh_token")
    form["refresh_token"].should eq("refresh-token-1")
    form["client_id"].should eq("client-id-1")
    form["client_secret"].should eq("client-secret-1")
    form["scope"].should eq("calendar.readonly")
    provider.refresh_count.should eq(1)
  end

  it "缓存命中：有效期内不再请求，到期后重新刷新" do
    clock = OAuthSpecClock.new
    transport = OAuthFakeTransport.new(
      oauth_response(200, ok_body("ya29-first", 3600)),
      oauth_response(200, ok_body("ya29-second", 3600))
    )
    provider = oauth_provider(transport, clock)

    provider.token.should eq("ya29-first")
    clock.tick(3500) # expires_in 3600 − 偏移 60 = 3540 秒有效
    provider.token.should eq("ya29-first")
    transport.sent.size.should eq(1)
    clock.tick(60)
    provider.token.should eq("ya29-second")
    transport.sent.size.should eq(2)
    provider.refresh_count.should eq(2)
  end

  it "expires_in 缺省按一小时；scope 省略时表单不带 scope" do
    clock = OAuthSpecClock.new
    transport = OAuthFakeTransport.new(oauth_response(200, ok_body("ya29-default", nil)))
    provider = oauth_provider(transport, clock)

    provider.token.should eq("ya29-default")
    transport.form["scope"]?.should be_nil
    clock.tick(3530)
    provider.token.should eq("ya29-default")
    transport.sent.size.should eq(1)
  end

  it "400 invalid_grant → AuthRevokedError：消息带错误码，但不含 refresh_token 与 client_secret" do
    transport = OAuthFakeTransport.new(
      oauth_response(400, %({"error": "invalid_grant", "error_description": "Token has been expired or revoked."})))
    provider = oauth_provider(transport, OAuthSpecClock.new)

    error = expect_raises(::Sebas::Orchestration::Calendar::AuthRevokedError) { provider.token }
    error.code.should eq("auth_revoked")
    error.message.to_s.should contain("invalid_grant")
    error.message.to_s.should_not contain("refresh-token-1")
    error.message.to_s.should_not contain("client-secret-1")
    transport.sent.size.should eq(1)
  end

  it "401 同样判凭据撤销；5xx 判 unknown 且不缓存坏结果，下一次调用会再请求" do
    unauthorized = oauth_provider(
      OAuthFakeTransport.new(oauth_response(401, %({"error": "invalid_client"}))), OAuthSpecClock.new)
    expect_raises(::Sebas::Orchestration::Calendar::AuthRevokedError) { unauthorized.token }

    clock = OAuthSpecClock.new
    transport = OAuthFakeTransport.new(
      oauth_response(503, %({"error": "temporarily_unavailable"})),
      oauth_response(200, ok_body("ya29-after-outage", 3600))
    )
    provider = oauth_provider(transport, clock)
    failure = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) { provider.token }
    failure.code.should eq("token_refresh_failed")
    provider.token.should eq("ya29-after-outage")
    transport.sent.size.should eq(2)
  end

  it "畸形响应（缺 access_token / 非法 JSON / token 含换行）fail-closed，不产出空 token" do
    [
      oauth_response(200, %({"token_type": "Bearer"})),
      oauth_response(200, "<html>login</html>"),
      oauth_response(200, %({"access_token": "abc\\ndef", "expires_in": 3600})),
    ].each do |bad|
      transport = OAuthFakeTransport.new(bad)
      error = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
        oauth_provider(transport, OAuthSpecClock.new).token
      end
      error.code.should eq("invalid_token_response")
    end
  end

  it "网络/TLS 异常归 UnknownSyncError(network_error)，不穿透成裸异常" do
    transport = OAuthFakeTransport.new
    transport.failure = IO::EOFError.new("connection reset")
    error = expect_raises(::Sebas::Orchestration::Calendar::UnknownSyncError) do
      oauth_provider(transport, OAuthSpecClock.new).token
    end
    error.code.should eq("network_error")
  end

  it "token_url 只许 https 或回环 http，且不得内嵌 userinfo（CWE-319）" do
    ["http://oauth.example.test/token", "https://user:pass@oauth.example.test/token", "ftp://oauth.example.test/token", ""].each do |url|
      error = expect_raises(ArgumentError) do
        oauth_provider(OAuthFakeTransport.new, OAuthSpecClock.new, token_url: url)
      end
      error.message.to_s.should contain("token_url")
    end
    ["https://oauth.example.test/token", "http://127.0.0.1:9999/token", "http://localhost:9999/token"].each do |url|
      oauth_provider(OAuthFakeTransport.new, OAuthSpecClock.new, token_url: url).token_url.should eq(url)
    end
  end
end
