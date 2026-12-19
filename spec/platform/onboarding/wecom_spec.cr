# spec-external-ok: onboarding 协议固定端点 work.weixin.qq.com（QR 载荷与端点白名单断言需要真实域），零请求（#855）
require "spec"
require "json"
require "../../../src/platform/onboarding/wecom"

alias WecomNS = Sebas::Platform::Onboarding
alias WC = Sebas::Platform::Onboarding::Wecom

# 伪造企微扫码端点：只回放预置响应，记录请求 URL，绝不联网。
class WecomFakeTransport < WC::Transport
  getter urls = [] of String

  def initialize(@responses : Array(WC::HttpResult))
  end

  def get(url : String) : WC::HttpResult
    @urls << url
    @responses.shift? || WC::HttpResult.new(500, "{}")
  end
end

private def wecom_ok(body : String) : WC::HttpResult
  WC::HttpResult.new(200, body)
end

private def wecom_generate_body(scode : String = "sc-1", auth_url : String = "https://work.weixin.qq.com/ai/qc?scode=sc-1") : String
  %({"errcode":0,"errmsg":"ok","data":{"scode":"#{scode}","auth_url":"#{auth_url}"}})
end

private def wecom_provider_with(*results : WC::HttpResult) : {WC::Provider, WecomFakeTransport}
  transport = WecomFakeTransport.new(results.to_a)
  {WC::Provider.new(transport), transport}
end

describe Sebas::Platform::Onboarding::Wecom do
  describe "endpoint allowlist" do
    it "rejects a non-allowlisted host without sending a request" do
      transport = WecomFakeTransport.new([] of WC::HttpResult)
      expect_raises(WC::EndpointNotAllowedError) do
        WC::Provider.new(transport, "https://evil.example.com")
      end
      transport.urls.should be_empty
    end

    it "rejects a poll domain outside the allowlist" do
      provider = WC::Provider.new(WecomFakeTransport.new([] of WC::HttpResult))
      expect_raises(WC::EndpointNotAllowedError) do
        provider.poll(WecomNS::PollState.new("https://attacker.example.com", "sc-1"))
      end
    end
  end

  describe "begin" do
    it "calls generate with source and plat and returns a BeginResult" do
      provider, transport = wecom_provider_with(wecom_ok(wecom_generate_body))
      result = provider.begin_authorization(1000_i64)
      result.verification_url.should eq("https://work.weixin.qq.com/ai/qc?scode=sc-1")
      result.interval.should eq(3)
      result.expires_in.should eq(300)
      result.domain.should eq(WC::ACCOUNTS_BASE)
      transport.urls.first.should eq("#{WC::ACCOUNTS_BASE}#{WC::GENERATE_PATH}?source=sebas&plat=#{WC.os_plat}")
    end

    it "takes interval and expires_in from the platform when present" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"scode":"sc-2","auth_url":"https://work.weixin.qq.com/x","interval":7,"expires_in":120}})))[0]
      result = provider.begin_authorization(1000_i64)
      result.interval.should eq(7)
      result.expires_in.should eq(120)
    end

    it "fails when scode is missing" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"auth_url":"https://work.weixin.qq.com/x"}})))[0]
      expect_raises(WC::RegistrationError) { provider.begin_authorization(1000_i64) }
    end

    it "fails when auth_url is missing" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"scode":"sc-3"}})))[0]
      expect_raises(WC::RegistrationError) { provider.begin_authorization(1000_i64) }
    end

    it "fails on a non-zero errcode" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":40001,"errmsg":"invalid"})))[0]
      ex = expect_raises(WC::RegistrationError) { provider.begin_authorization(1000_i64) }
      ex.message.to_s.should contain("errcode=40001")
    end

    it "fails on a non-2xx response" do
      provider = wecom_provider_with(WC::HttpResult.new(502, "bad gateway"))[0]
      expect_raises(WC::RegistrationError) { provider.begin_authorization(1000_i64) }
    end
  end

  describe "poll state paths" do
    it "maps success with bot_info to authorized and exposes bot_id/aibot_secret" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"success","bot_info":{"botid":"b-1","secret":"sec-1"}}})))[0]
      outcome = provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1"))
      outcome.status.should eq(WecomNS::PollStatus::Authorized)
      creds = provider.credentials
      creds["bot_id"].should eq("b-1")
      creds["aibot_secret"].should eq("sec-1")
    end

    it "queries the allowlisted host with the scode" do
      provider, transport = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"waiting"}})))
      provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-abc"))
      transport.urls.first.should eq("#{WC::ACCOUNTS_BASE}#{WC::QUERY_PATH}?scode=sc-abc")
    end

    it "maps expired to expired" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"expired"}})))[0]
      provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1")).status.should eq(WecomNS::PollStatus::Expired)
    end

    it "maps timeout to expired" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"timeout"}})))[0]
      provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1")).status.should eq(WecomNS::PollStatus::Expired)
    end

    it "maps fail to denied" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"fail"}})))[0]
      provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1")).status.should eq(WecomNS::PollStatus::Denied)
    end

    it "maps any other status to waiting" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"waiting"}})))[0]
      provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1")).status.should eq(WecomNS::PollStatus::Waiting)
    end

    it "fails instead of faking success when bot_info is missing" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"success"}})))[0]
      expect_raises(WecomNS::CredentialMissingError) do
        provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1"))
      end
      expect_raises(WecomNS::CredentialMissingError) { provider.credentials }
    end

    it "fails when bot_info lacks the secret" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":0,"data":{"status":"success","bot_info":{"botid":"b-1"}}})))[0]
      expect_raises(WecomNS::CredentialMissingError) do
        provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1"))
      end
    end

    it "fails on a non-zero errcode" do
      provider = wecom_provider_with(wecom_ok(%({"errcode":40001,"errmsg":"bad"})))[0]
      expect_raises(WC::RegistrationError) do
        provider.poll(WecomNS::PollState.new(WC::ACCOUNTS_BASE, "sc-1"))
      end
    end
  end

  describe "pure helpers" do
    it "derives host and normalizes base" do
      WC.host_of("https://work.weixin.qq.com").should eq("work.weixin.qq.com")
      WC.normalize("https://work.weixin.qq.com/").should eq("https://work.weixin.qq.com")
      WC.normalize("").should eq(WC::ACCOUNTS_BASE)
    end

    it "reports a platform code in 1..3" do
      {"1", "2", "3"}.should contain(WC.os_plat)
    end
  end
end

describe "Onboarding state machine driven by the wecom adapter" do
  it "walks waiting -> authorized -> credential store" do
    provider = wecom_provider_with(
      wecom_ok(wecom_generate_body),
      wecom_ok(%({"errcode":0,"data":{"status":"waiting"}})),
      wecom_ok(%({"errcode":0,"data":{"status":"success","bot_info":{"botid":"b-9","secret":"sec-9"}}})),
    )[0]
    session = WecomNS::Session.new
    attempt = session.begin_attempt(provider.begin_authorization(1000_i64), 1000_i64)
    session.start_polling(attempt.id, 1000_i64)
    session.poll(attempt.id, provider.poll(WecomNS::PollState.new(attempt.domain, "sc-1")), 1000_i64)
    attempt.phase.should eq(WecomNS::Phase::Polling)
    session.poll(attempt.id, provider.poll(WecomNS::PollState.new(attempt.domain, "sc-1")), 1010_i64)
    attempt.phase.should eq(WecomNS::Phase::Authorized)
    attempt.advance(1010_i64)
    attempt.phase.should eq(WecomNS::Phase::CredentialStore)
    provider.credentials["bot_id"].should eq("b-9")
  end

  it "cancels the previous attempt so duplicate scans cannot run in parallel" do
    provider = wecom_provider_with(
      wecom_ok(wecom_generate_body("sc-1")),
      wecom_ok(wecom_generate_body("sc-2")),
    )[0]
    session = WecomNS::Session.new
    first = session.begin_attempt(provider.begin_authorization(1000_i64), 1000_i64)
    second = session.begin_attempt(provider.begin_authorization(1000_i64), 1000_i64)
    first.phase.should eq(WecomNS::Phase::Cancelled)
    second.phase.should eq(WecomNS::Phase::QrReady)
    expect_raises(WecomNS::StaleAttemptError) do
      session.poll(first.id, WecomNS::PollOutcome.new(WecomNS::PollStatus::Waiting), 1000_i64)
    end
  end
end
