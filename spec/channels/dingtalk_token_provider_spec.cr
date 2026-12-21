# spec-external-ok: 钉钉 accessToken 端点形状与缓存行为断言，只有本机
# 127.0.0.1:0 的 HTTP::Server 替身，零外部网络、零真实凭据（M10.3-WP2 #888）。
require "spec"
require "http/server"
require "json"
require "../../src/channels/common/token_provider"

# 录制请求并按脚本应答的本地 token 替身；脚本耗尽后重复最后一条。
private def dk_token_server(script : Array({Int32, String}), &)
  calls = Atomic(Int32).new(0)
  requests = [] of {String, String, String?, String}
  server = HTTP::Server.new do |ctx|
    idx = calls.add(1) # Atomic#add 返回旧值：首次为 0
    status, resp_body = script[Math.min(idx, script.size - 1)]
    req_body = ctx.request.body.try(&.gets_to_end) || ""
    requests << {ctx.request.method, ctx.request.path,
                 ctx.request.headers["Content-Type"]?, req_body}
    ctx.response.status_code = status
    ctx.response.content_type = "application/json"
    ctx.response.print(resp_body)
  end
  addr = server.bind_tcp("127.0.0.1", 0)
  spawn { server.listen }
  begin
    yield addr.port, -> { calls.get }, requests
  ensure
    server.close
  end
end

describe Sebas::Channels::Common::DingtalkTokenProvider do
  it "POSTs /v1.0/oauth2/accessToken with appKey/appSecret and caches within validity" do
    script = [
      {200, %({"accessToken":"tok-1","expireIn":7200})},
      {200, %({"accessToken":"tok-2","expireIn":7200})},
    ]
    dk_token_server(script) do |port, calls, requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}/")
      token = provider.token
      token.value.should eq("tok-1")
      token.expires_at.should be > Time.utc + 1.hour
      token.expires_at.should be < Time.utc + 3.hours
      provider.token.value.should eq("tok-1")
      calls.call.should eq(1) # 有效期内缓存命中

      requests.size.should eq(1)
      method, path, content_type, body = requests[0]
      method.should eq("POST")
      path.should eq("/v1.0/oauth2/accessToken")
      content_type.to_s.should start_with("application/json")
      payload = JSON.parse(body).as_h
      payload.keys.sort!.should eq(["appKey", "appSecret"])
      payload["appKey"].as_s.should eq("ding-app-1")
      payload["appSecret"].as_s.should eq("sec-ding-secret")
    end
  end

  it "invalidate clears the cache and refetches a fresh token" do
    script = [
      {200, %({"accessToken":"tok-before","expireIn":7200})},
      {200, %({"accessToken":"tok-after","expireIn":7200})},
    ]
    dk_token_server(script) do |port, calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      provider.token.value.should eq("tok-before")
      provider.invalidate
      provider.token.value.should eq("tok-after")
      calls.call.should eq(2)
    end
  end

  it "refreshes early when expireIn is shorter than the 30 minute buffer" do
    script = [
      {200, %({"accessToken":"short-1","expireIn":600})},
      {200, %({"accessToken":"short-2","expireIn":600})},
      {200, %({"accessToken":"default-expiry","expireIn":7200})},
    ]
    dk_token_server(script) do |port, calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      provider.token.expires_at.should be < Time.utc + 11.minutes
      provider.token.value.should eq("short-2") # 剩余 10min < 30min → 提前刷新
      calls.call.should eq(2)

      defaulted = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      token = defaulted.token
      token.value.should eq("default-expiry")
      token.expires_at.should be > Time.utc + 1.hour
    end
  end

  it "fails typed with status on non-2xx and never leaks secret or response body" do
    script = [
      {401, %({"error":"invalid","accessToken":"leaked-token","echo":"sec-ding-secret"})},
    ]
    dk_token_server(script) do |port, calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      error = expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
      error.message.to_s.should contain("http 401")
      error.message.to_s.should_not contain("sec-ding-secret")
      error.message.to_s.should_not contain("leaked-token")
      error.message.to_s.should_not contain("invalid")
      calls.call.should eq(1)

      # 失败不写入缓存：下一次调用仍会重试。
      expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
      calls.call.should eq(2)
    end
  end

  it "fails typed on non-JSON body and missing/empty accessToken" do
    script = [
      {200, "not-json"},
      {200, %({"expireIn":7200})},
      {200, %({"accessToken":"","expireIn":7200})},
    ]
    dk_token_server(script) do |port, calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")

      bad_json = expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
      bad_json.message.to_s.should contain("invalid JSON")
      bad_json.message.to_s.should_not contain("sec-ding-secret")
      calls.call.should eq(1)

      missing = expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
      missing.message.to_s.should contain("missing accessToken")
      missing.message.to_s.should_not contain("sec-ding-secret")
      calls.call.should eq(2)

      empty = expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
      empty.message.to_s.should contain("missing accessToken")
      calls.call.should eq(3)
    end
  end

  it "snapshot reports unknown then valid/expiring without triggering a fetch" do
    script = [
      {200, %({"accessToken":"tok-valid","expireIn":7200})},
      {200, %({"accessToken":"tok-short","expireIn":600})},
    ]
    dk_token_server(script) do |port, calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      provider.snapshot.state.should eq("unknown")
      provider.snapshot.expires_at.should be_nil
      calls.call.should eq(0) # 快照不触发 fetch

      provider.token
      snapshot = provider.snapshot
      snapshot.state.should eq("valid")
      snapshot.expires_at.should_not be_nil
      calls.call.should eq(1)
      provider.snapshot.state.should eq("valid")
      calls.call.should eq(1)

      provider.invalidate
      provider.snapshot.state.should eq("unknown") # 失效后未刷新不造示意值
      calls.call.should eq(1)

      short = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      short.token
      expiring = short.snapshot
      expiring.state.should eq("expiring")
      expiring.expires_at.should_not be_nil
      calls.call.should eq(2)
      short.snapshot.state.should eq("expiring")
      calls.call.should eq(2)
    end
  end

  it "feeds ACCOUNTS_EVENTS token_refresh on success and failure without leaking secrets" do
    script = [
      {200, %({"accessToken":"tok-ok","expireIn":7200})},
      {401, %({"error":"denied","echo":"sec-ding-secret"})},
    ]
    ring = Sebas::Channels::Common::ACCOUNT_EVENTS
    probe_id = "dingtalk-spec-#{Random::Secure.hex(6)}"
    dk_token_server(script) do |port, _calls, _requests|
      provider = Sebas::Channels::Common::DingtalkTokenProvider.new(
        "ding-app-1", "sec-ding-secret", base_url: "http://127.0.0.1:#{port}")
      provider.observes("dingtalk", probe_id)
      begin
        provider.token
        ring.last_error("dingtalk", probe_id).should be_nil
        ring.last_success_at("dingtalk", probe_id).should_not be_nil

        provider.invalidate
        expect_raises(Sebas::Channels::Common::TokenFetchError) { provider.token }
        error = ring.last_error("dingtalk", probe_id) || raise("refresh failure not recorded")
        error.operation.should eq("token_refresh")
        error.message.to_s.should contain("TokenFetchError")
        error.message.to_s.should_not contain("sec-ding-secret")
      ensure
        ring.clear("dingtalk", probe_id)
      end
    end
  end
end
