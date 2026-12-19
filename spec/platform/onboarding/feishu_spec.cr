# spec-external-ok: onboarding 协议固定端点 open.feishu.cn / accounts.feishu.cn 与填充样本，域语义与白名单覆盖需要真实平台域形状，零请求（#855）
require "spec"
require "json"
require "base64"
require "compress/gzip"
require "../../../src/platform/onboarding/feishu"

alias OnboardingNS = Sebas::Platform::Onboarding
alias FS = Sebas::Platform::Onboarding::Feishu

# 伪造 registration 端点：只回放预置响应，记录收到的表单，绝不联网。
class FakeTransport < FS::Transport
  getter calls = [] of {String, Hash(String, String)}

  def initialize(@responses : Array(FS::HttpResult))
  end

  def post(url : String, form : Hash(String, String)) : FS::HttpResult
    @calls << {url, form}
    @responses.shift? || FS::HttpResult.new(500, %({"error":"no_response"}))
  end
end

private def ok(body : String) : FS::HttpResult
  FS::HttpResult.new(200, body)
end

private def begin_body(url : String = "https://open.feishu.cn/page/launcher?user_code=ABC") : String
  %({"device_code":"dev-1","user_code":"ABC","verification_uri_complete":"#{url}","interval":5,"expires_in":3600})
end

private def provider_with(*results : FS::HttpResult) : {FS::Provider, FakeTransport}
  transport = FakeTransport.new(results.to_a)
  {FS::Provider.new(transport), transport}
end

describe Sebas::Platform::Onboarding::Feishu do
  describe "endpoint allowlist" do
    it "rejects a non-allowlisted host without sending a request" do
      transport = FakeTransport.new([] of FS::HttpResult)
      expect_raises(FS::EndpointNotAllowedError) do
        FS::Provider.new(transport, "https://evil.example.com")
      end
      transport.calls.should be_empty
    end

    it "reports larksuite.com for the larksuite account system" do
      provider = FS::Provider.new(FakeTransport.new([] of FS::HttpResult), FS::LARK_ACCOUNTS)
      provider.platform.should eq("larksuite.com")
    end

    it "rejects a poll domain outside the allowlist" do
      provider = FS::Provider.new(FakeTransport.new([] of FS::HttpResult))
      expect_raises(FS::EndpointNotAllowedError) do
        provider.poll(OnboardingNS::PollState.new("https://attacker.example.com", "dev-1"))
      end
    end
  end

  describe "begin" do
    it "sends the protocol fields and returns a BeginResult" do
      provider, transport = provider_with(ok(begin_body))
      result = provider.begin_authorization(1000_i64)
      result.interval.should eq(5)
      result.expires_in.should eq(3600)
      result.domain.should eq(FS::FEISHU_ACCOUNTS)
      result.verification_url.should contain("user_code=ABC")
      result.verification_url.should contain("source=sebas")

      url, form = transport.calls.first
      url.should eq("#{FS::FEISHU_ACCOUNTS}#{FS::REGISTRATION_PATH}")
      form["action"].should eq("begin")
      form["archetype"].should eq("PersonalAgent")
      form["auth_method"].should eq("client_secret")
      form["request_user_info"].should eq("open_id")
      form["createOnly"].should eq("true")
      form["addons"].should_not be_empty
    end

    it "fails when device_code is missing" do
      provider = provider_with(ok(%({"verification_uri":"https://x/y"})))[0]
      expect_raises(FS::RegistrationError) { provider.begin_authorization(1000_i64) }
    end

    it "fails on a non-2xx response" do
      provider = provider_with(FS::HttpResult.new(502, "bad gateway"))[0]
      expect_raises(FS::RegistrationError) { provider.begin_authorization(1000_i64) }
    end
  end

  describe "poll state paths" do
    it "maps authorization_pending to waiting" do
      provider = provider_with(ok(%({"error":"authorization_pending"})))[0]
      outcome = provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      outcome.status.should eq(OnboardingNS::PollStatus::Waiting)
    end

    it "takes the server interval delta for slow_down" do
      provider = provider_with(ok(%({"error":"slow_down","interval":10})))[0]
      outcome = provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      outcome.status.should eq(OnboardingNS::PollStatus::SlowDown)
      outcome.interval_delta.should eq(10)
    end

    it "maps access_denied to denied" do
      provider = provider_with(ok(%({"error":"access_denied"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Denied)
    end

    it "maps expired_token to expired" do
      provider = provider_with(ok(%({"error":"expired_token"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Expired)
    end
  end

  # RFC 8628 §3.5：轮询态以非 2xx + error body 表达。真实端点 2026-12-18 实证
  # 未授权 poll → HTTP 400 + {"error":"authorization_pending","code":20094}，
  # 此前非 2xx 一律 raise，首次真机扫码即中断（主用人手机端已建应用）。
  describe "poll RFC 8628 non-2xx error bodies" do
    it "maps a 400 authorization_pending body to waiting" do
      provider = provider_with(FS::HttpResult.new(400,
        %({"error":"authorization_pending","error_description":"","code":20094})))[0]
      outcome = provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      outcome.status.should eq(OnboardingNS::PollStatus::Waiting)
    end

    it "maps a 400 slow_down body to slow_down with server interval" do
      provider = provider_with(FS::HttpResult.new(400,
        %({"error":"slow_down","interval":10})))[0]
      outcome = provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      outcome.status.should eq(OnboardingNS::PollStatus::SlowDown)
      outcome.interval_delta.should eq(10)
    end

    it "maps a 400 access_denied body to denied" do
      provider = provider_with(FS::HttpResult.new(400, %({"error":"access_denied"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Denied)
    end

    it "maps a 400 expired_token body to expired" do
      provider = provider_with(FS::HttpResult.new(400, %({"error":"expired_token"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Expired)
    end

    it "still fails on a 400 without an error field" do
      provider = provider_with(FS::HttpResult.new(400, %({"code":12345})))[0]
      error = expect_raises(FS::RegistrationError) do
        provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      end
      error.message.to_s.should contain("http 400")
    end
  end

  describe "begin non-2xx" do
    it "keeps failing on a 400 error body" do
      provider = provider_with(FS::HttpResult.new(400, %({"error":"invalid_request","code":20091})))[0]
      expect_raises(FS::RegistrationError) { provider.begin_authorization(1000_i64) }
    end
  end

  describe "poll outcomes" do
    it "returns authorized with app_id and app_secret" do
      provider = provider_with(ok(%({"client_id":"cli_1","client_secret":"sec_1","user_info":{"open_id":"ou_1"},"tenant_brand":"feishu"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Authorized)
      creds = provider.credentials
      creds["app_id"].should eq("cli_1")
      creds["app_secret"].should eq("sec_1")
      provider.platform.should eq("feishu.cn")
    end

    it "labels a lark tenant as larksuite.com" do
      provider = provider_with(ok(%({"client_id":"cli_2","client_secret":"sec_2","tenant_brand":"lark"})))[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::Authorized)
      provider.platform.should eq("larksuite.com")
    end

    it "switches domain once for a lark tenant without credentials" do
      provider = provider_with(ok(%({"tenant_brand":"lark","user_info":{"open_id":"ou_1"}})))[0]
      outcome = provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      outcome.status.should eq(OnboardingNS::PollStatus::DomainSwitch)
      outcome.domain.should eq(FS::LARK_ACCOUNTS)
      provider.domain_switched?.should be_true
    end

    it "fails instead of switching twice when credentials stay missing" do
      provider = provider_with(
        ok(%({"tenant_brand":"lark"})),
        ok(%({"tenant_brand":"lark"})),
      )[0]
      provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1")).status.should eq(OnboardingNS::PollStatus::DomainSwitch)
      expect_raises(OnboardingNS::CredentialMissingError) do
        provider.poll(OnboardingNS::PollState.new(FS::LARK_ACCOUNTS, "dev-1"))
      end
    end

    it "never fakes success for a non-lark tenant with missing credentials" do
      provider = provider_with(ok(%({"tenant_brand":"feishu","client_id":"cli_3"})))[0]
      expect_raises(OnboardingNS::CredentialMissingError) do
        provider.poll(OnboardingNS::PollState.new(FS::FEISHU_ACCOUNTS, "dev-1"))
      end
      expect_raises(OnboardingNS::CredentialMissingError) { provider.credentials }
    end
  end

  describe "addons encoding" do
    it "round-trips through gzip and base64url unpadded" do
      addons = FS::Addons.default
      encoded = addons.encode
      encoded.should_not contain("=")
      decoded = FS::Addons.decode(encoded)
      decoded.tenant_scopes.should eq(["im:message:send_as_bot", "im:message"])
      decoded.user_scopes.should be_empty
      decoded.events.should eq(["im.message.receive_v1"])
      decoded.callbacks.should eq(["card.action.trigger"])
      decoded.preset.should be_false
    end

    it "keeps a fixed JSON shape for the default addons" do
      payload = FS::Addons.default.to_payload
      payload["preset"].as_bool.should be_false
      payload["scopes"]["tenant"].as_a.map(&.as_s).should eq(["im:message:send_as_bot", "im:message"])
      payload["events"].as_a.map(&.as_s).should eq(["im.message.receive_v1"])
      payload["callbacks"].as_a.map(&.as_s).should eq(["card.action.trigger"])
    end
  end

  describe "pure helpers" do
    it "appends from and source without overriding existing values" do
      FS.with_source("https://open.feishu.cn/page/launcher?user_code=A", "sebas")
        .should eq("https://open.feishu.cn/page/launcher?user_code=A&from=sebas&source=sebas")
      FS.with_source("https://open.feishu.cn/x?from=hermes", "sebas").should contain("from=hermes")
    end

    it "derives host and platform" do
      FS.host_of("https://accounts.feishu.cn").should eq("accounts.feishu.cn")
      FS.platform_for("accounts.larksuite.com").should eq("larksuite.com")
      FS.platform_for("accounts.feishu.cn").should eq("feishu.cn")
    end
  end
end

# 状态机与适配器联调：begin -> pending -> slow_down -> authorized -> 落地链。
describe "Onboarding state machine driven by the feishu adapter" do
  it "widens the interval on slow_down then advances to credential store" do
    provider = provider_with(
      ok(begin_body),
      ok(%({"error":"authorization_pending"})),
      ok(%({"error":"slow_down","interval":5})),
      ok(%({"client_id":"cli_9","client_secret":"sec_9","tenant_brand":"feishu"})),
    )[0]
    session = OnboardingNS::Session.new
    attempt = session.begin_attempt(provider.begin_authorization(1000_i64), 1000_i64)
    session.start_polling(attempt.id, 1000_i64)
    session.poll(attempt.id, provider.poll(OnboardingNS::PollState.new(attempt.domain, "dev-1")), 1000_i64)
    attempt.interval.should eq(5)
    session.poll(attempt.id, provider.poll(OnboardingNS::PollState.new(attempt.domain, "dev-1")), 1010_i64)
    attempt.interval.should eq(10)
    session.poll(attempt.id, provider.poll(OnboardingNS::PollState.new(attempt.domain, "dev-1")), 1020_i64)
    attempt.phase.should eq(OnboardingNS::Phase::Authorized)
    attempt.advance(1020_i64)
    attempt.phase.should eq(OnboardingNS::Phase::CredentialStore)
    provider.credentials["app_id"].should eq("cli_9")
  end
end
