# spec-external-ok: 钉钉注册协议固定端点 oapi.dingtalk.com 与状态字面量需要真实
# 平台域形状；全部经录制 transport 回放，零网络（M10.3-WP1 #887，真机验证留 WP6）。
require "spec"
require "json"
require "../../../src/platform/onboarding/dingtalk"

alias DtNS = Sebas::Platform::Onboarding
alias Dt = Sebas::Platform::Onboarding::Dingtalk

class FakeDingtalkTransport < Dt::Transport
  getter calls = [] of {String, String, Int32}

  def initialize(@responses : Array(Dt::HttpResult))
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : Dt::HttpResult
    @calls << {url, body.to_json, timeout_s}
    @responses.shift? || Dt::HttpResult.new(500, "{}")
  end
end

private def dt_ok(body : String) : Dt::HttpResult
  Dt::HttpResult.new(200, body)
end

private def dt_provider(*responses : Dt::HttpResult) : {Dt::Provider, FakeDingtalkTransport}
  transport = FakeDingtalkTransport.new(responses.to_a)
  {Dt::Provider.new(transport), transport}
end

private def dt_init_body(nonce : String = "s3cr3t-nonce") : String
  %({"errcode":0,"nonce":"#{nonce}","expires_in":300})
end

private def dt_begin_body(device_code : String = "dev-1") : String
  %({"device_code":"#{device_code}","user_code":"ABCD","verification_uri_complete":"https://open.dingtalk.com/qr/abc","expires_in":7200,"interval":2})
end

private def dt_poll_state(domain : String = Dt::DEFAULT_BASE,
                          device_code : String = "dev-1") : DtNS::PollState
  DtNS::PollState.new(domain, device_code)
end

describe Sebas::Platform::Onboarding::Dingtalk do
  describe "endpoint allowlist" do
    it "非白名单或非 HTTPS 构造即拒，不发起请求" do
      transport = FakeDingtalkTransport.new([] of Dt::HttpResult)
      expect_raises(Dt::EndpointNotAllowedError) do
        Dt::Provider.new(transport, "https://evil.example.com")
      end
      expect_raises(Dt::EndpointNotAllowedError) do
        Dt::Provider.new(transport, "http://oapi.dingtalk.com")
      end
      transport.calls.should be_empty
    end

    it "poll 域越界直接拒绝，不发起请求" do
      transport = FakeDingtalkTransport.new([] of Dt::HttpResult)
      provider = Dt::Provider.new(transport)
      expect_raises(Dt::EndpointNotAllowedError) do
        provider.poll(dt_poll_state("https://attacker.example.com"))
      end
      transport.calls.should be_empty
    end
  end

  describe "begin" do
    it "init 携带官方已支持的 source=openClaw，再把内存 nonce 传给 begin；二维码用 verification_uri_complete" do
      provider, transport = dt_provider(dt_ok(dt_init_body), dt_ok(dt_begin_body))
      began = provider.begin_authorization(1000_i64)
      began.verification_url.should eq("https://open.dingtalk.com/qr/abc")
      began.expires_in.should eq(7200)
      began.interval.should eq(2)
      began.domain.should eq(Dt::DEFAULT_BASE)
      provider.device_code.should eq("dev-1")
      provider.creator.should be_nil
      provider.verify_capable?.should be_false
      began.to_s.should_not contain("s3cr3t-nonce")
      expect_raises(DtNS::CredentialMissingError) { provider.credentials }

      transport.calls.size.should eq(2)
      transport.calls[0][0].should eq("https://oapi.dingtalk.com/app/registration/init")
      transport.calls[0][1].should eq(%({"source":"openClaw"}))
      transport.calls[1][0].should eq("https://oapi.dingtalk.com/app/registration/begin")
      transport.calls[1][1].should eq(%({"nonce":"s3cr3t-nonce"}))
    end

    it "init 缺 nonce 或 errcode 非 0：失败且不调用 begin" do
      provider, transport = dt_provider(dt_ok(%({"errcode":0})))
      expect_raises(Dt::RegistrationError, /缺少 nonce/) { provider.begin_authorization(1000_i64) }
      transport.calls.size.should eq(1)

      provider2, transport2 = dt_provider(dt_ok(%({"errcode":1001,"errmsg":"bad"})))
      error = expect_raises(Dt::RegistrationError) { provider2.begin_authorization(1000_i64) }
      error.message.to_s.should contain("errcode=1001")
      transport2.calls.size.should eq(1)
    end

    it "begin 缺 device_code / verification_uri_complete / 合法间隔：拒绝写半套凭据" do
      provider, _ = dt_provider(dt_ok(dt_init_body),
        dt_ok(%({"verification_uri_complete":"https://open.dingtalk.com/qr/abc","expires_in":7200,"interval":2})))
      expect_raises(Dt::RegistrationError, /缺少 device_code/) { provider.begin_authorization(1000_i64) }
      expect_raises(DtNS::CredentialMissingError) { provider.credentials }

      provider2, _ = dt_provider(dt_ok(dt_init_body),
        dt_ok(%({"device_code":"dev-1","expires_in":7200,"interval":2})))
      expect_raises(Dt::RegistrationError, /verification_uri_complete/) do
        provider2.begin_authorization(1000_i64)
      end

      provider3, _ = dt_provider(dt_ok(dt_init_body),
        dt_ok(%({"device_code":"dev-1","verification_uri_complete":"https://open.dingtalk.com/qr/abc"})))
      expect_raises(Dt::RegistrationError, /expires_in/) { provider3.begin_authorization(1000_i64) }
      expect_raises(DtNS::CredentialMissingError) { provider3.credentials }
    end

    it "非 2xx 不回显响应正文或秘密" do
      provider, transport = dt_provider(Dt::HttpResult.new(502, %({"client_secret":"leak-me"})))
      error = expect_raises(Dt::RegistrationError) { provider.begin_authorization(1000_i64) }
      error.message.to_s.should contain("HTTP 502")
      error.message.to_s.should_not contain("leak-me")
      transport.calls.size.should eq(1)
    end
  end

  describe "poll 状态映射" do
    it "WAITING → Waiting；提交 device_code 且默认超时" do
      provider, transport = dt_provider(dt_ok(%({"status":"WAITING"})))
      outcome = provider.poll(dt_poll_state)
      outcome.status.waiting?.should be_true
      transport.calls.size.should eq(1)
      transport.calls[0][0].should eq("https://oapi.dingtalk.com/app/registration/poll")
      transport.calls[0][1].should eq(%({"device_code":"dev-1"}))
      transport.calls[0][2].should eq(Dt::TIMEOUT_S)
    end

    it "SUCCESS 齐全 → Authorized，credentials 为 {client_id, client_secret}" do
      provider, _ = dt_provider(dt_ok(%({"status":"SUCCESS","client_id":"ding-app-1","client_secret":"sec-ding"})))
      outcome = provider.poll(dt_poll_state)
      outcome.status.authorized?.should be_true
      provider.credentials.should eq({"client_id" => "ding-app-1", "client_secret" => "sec-ding"})
      provider.creator.should be_nil
    end

    it "SUCCESS 缺任一凭据 → RegistrationError，不写半套凭据" do
      provider, _ = dt_provider(dt_ok(%({"status":"SUCCESS","client_id":"ding-app-1"})))
      expect_raises(Dt::RegistrationError, /拒绝写半套凭据/) { provider.poll(dt_poll_state) }
      expect_raises(DtNS::CredentialMissingError) { provider.credentials }
    end

    it "EXPIRED → Expired；未知状态 → RegistrationError" do
      provider, _ = dt_provider(dt_ok(%({"status":"EXPIRED"})))
      provider.poll(dt_poll_state).status.expired?.should be_true

      provider2, _ = dt_provider(dt_ok(%({"status":"MYSTERY"})))
      expect_raises(Dt::RegistrationError, /未知状态/) { provider2.poll(dt_poll_state) }
    end

    it "FAIL：fail_reason 进 PollOutcome.detail 并落到 Attempt.detail；nonce/device_code 脱敏" do
      provider, _ = dt_provider(dt_ok(dt_init_body), dt_ok(dt_begin_body),
        dt_ok(%({"status":"FAIL","fail_reason":"用户拒绝 dev-1，请求 s3cr3t-nonce"})))
      began = provider.begin_authorization(1000_i64)
      outcome = provider.poll(dt_poll_state)
      outcome.status.denied?.should be_true
      detail = outcome.detail || raise "expected fail detail"
      detail.should contain("用户拒绝")
      detail.should contain("[已脱敏]")
      detail.should_not contain("dev-1")
      detail.should_not contain("s3cr3t-nonce")

      session = DtNS::Session.new
      attempt = session.begin_attempt(began, 1000_i64)
      session.start_polling(attempt.id, 1000_i64)
      session.poll(attempt.id, outcome, 1010_i64)
      attempt.phase.denied?.should be_true
      attempt.detail.should eq(detail)
    end

    it "FAIL 脱敏覆盖本次实际发送的 state.device_code（异值且未先 begin）" do
      provider, _ = dt_provider(dt_ok(%({"status":"FAIL","fail_reason":"用户拒绝 effect-dev"})))
      outcome = provider.poll(dt_poll_state(device_code: "effect-dev"))
      outcome.status.denied?.should be_true
      detail = outcome.detail || raise "expected fail detail"
      detail.should contain("用户拒绝")
      detail.should_not contain("effect-dev")
      detail.should contain("[已脱敏]")
    end

    it "非 2xx / 非 JSON 均拒绝且不回显响应正文" do
      provider, _ = dt_provider(Dt::HttpResult.new(429, %({"client_secret":"leak-me"})))
      error = expect_raises(Dt::RegistrationError) { provider.poll(dt_poll_state) }
      error.message.to_s.should contain("HTTP 429")
      error.message.to_s.should_not contain("leak-me")

      provider2, _ = dt_provider(dt_ok("not-json"))
      expect_raises(Dt::RegistrationError, /合法 JSON/) { provider2.poll(dt_poll_state) }
    end
  end
end
