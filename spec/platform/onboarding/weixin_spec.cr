# spec-external-ok: iLink 协议固定端点 ilinkai.weixin.qq.com 与 §5.1 状态字面量，
# 状态映射与白名单覆盖需要真实平台域形状，零请求（#877，真机验证留 M10.2-WP9）。
require "spec"
require "json"
require "../../../src/platform/onboarding/weixin"

alias WXNS = Sebas::Platform::Onboarding
alias WX = Sebas::Platform::Onboarding::Weixin

# 录制替身：回放预置响应并记录请求（url/body），绝不联网。
class FakeWeixinTransport < WX::Transport
  getter calls = [] of {String, String}

  def initialize(@responses : Array(WX::HttpResult))
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : WX::HttpResult
    @calls << {url, body.to_json}
    @responses.shift? || WX::HttpResult.new(500, %({"status":"wait"}))
  end

  def get_json(url : String, timeout_s : Int32) : WX::HttpResult
    @calls << {url, ""}
    @responses.shift? || WX::HttpResult.new(500, %({"status":"wait"}))
  end
end

private def wx_ok(body : String) : WX::HttpResult
  WX::HttpResult.new(200, body)
end

private def wx_provider(*responses : WX::HttpResult) : {WX::Provider, FakeWeixinTransport}
  transport = FakeWeixinTransport.new(responses.to_a)
  {WX::Provider.new(transport), transport}
end

private def confirmed_body : String
  %({"status":"confirmed","ilink_bot_id":"wxbot@im.bot","bot_token":"sec_token","baseurl":"https://ilinkai.weixin.qq.com","ilink_user_id":"ou_wx_user"})
end

private def wx_poll_state(domain : String = ::Sebas::Platform::Config::WEIXIN_DEFAULT_API_BASE) : WXNS::PollState
  WXNS::PollState.new(domain, "qr-hex-1")
end

describe Sebas::Platform::Onboarding::Weixin do
  describe "endpoint allowlist" do
    it "非白名单 base 构造即拒，不发起请求" do
      transport = FakeWeixinTransport.new([] of WX::HttpResult)
      expect_raises(WX::EndpointNotAllowedError) do
        WX::Provider.new(transport, "https://evil.example.com")
      end
      transport.calls.should be_empty
    end

    it "poll 域越界直接拒绝" do
      transport = FakeWeixinTransport.new([] of WX::HttpResult)
      provider = WX::Provider.new(transport)
      expect_raises(WX::EndpointNotAllowedError) do
        provider.poll(wx_poll_state("https://attacker.example.com"))
      end
      transport.calls.should be_empty
    end

    it "local_token_list 超 10 个拒绝（TokenListTooLargeError）" do
      tokens = (1..11).map { |i| "token-#{i}" }
      transport = FakeWeixinTransport.new([] of WX::HttpResult)
      expect_raises(WX::TokenListTooLargeError) do
        WX::Provider.new(transport, local_token_list: tokens)
      end
      transport.calls.should be_empty
    end
  end

  describe "begin" do
    it "二维码只编码 qrcode_img_content 的 URL；本地策略 480s/1s" do
      provider, transport = wx_provider(wx_ok(%({"qrcode":"aabbccdd","qrcode_img_content":"https://open.weixin.qq.com/qr/aabbccdd"})))
      began = provider.begin_authorization(1000_i64)
      began.verification_url.should eq("https://open.weixin.qq.com/qr/aabbccdd")
      began.verification_url.should_not eq("aabbccdd") # 不编码裸 hex
      began.expires_in.should eq(WX::ATTEMPT_TTL_SECONDS)
      began.interval.should eq(WX::POLL_INTERVAL_SECONDS)
      provider.device_code.should eq("aabbccdd") # hex 只作轮询标识
      transport.calls.size.should eq(1)
      transport.calls[0][0].should eq("https://ilinkai.weixin.qq.com/ilink/bot/get_bot_qrcode?bot_type=3")
      transport.calls[0][1].should contain("local_token_list")
    end

    it "平台 ret 非 0：透出 err_msg，而不是笼统的未返回 qrcode" do
      provider, _t = wx_provider(wx_ok(%({"ret":1,"err_msg":"missing bot_type"})))
      expect_raises(WX::RegistrationError, /missing bot_type/) do
        provider.begin_authorization(1000_i64)
      end
    end
  end

  describe "状态映射（§5.1）" do
    it "wait/scaned → Waiting；scaned 未确认不得写凭据" do
      provider, transport = wx_provider(
        wx_ok(%({"status":"wait"})),
        wx_ok(%({"status":"scaned"})))
      provider.poll(wx_poll_state).status.waiting?.should be_true
      transport.calls.last[0].should eq("https://ilinkai.weixin.qq.com/ilink/bot/get_qrcode_status?qrcode=qr-hex-1")
      provider.poll(wx_poll_state).status.waiting?.should be_true
      expect_raises(WXNS::CredentialMissingError) do
        provider.credentials
      end
    end

    it "need_verifycode → VerificationRequired；verify 受理回 Waiting" do
      provider, transport = wx_provider(
        wx_ok(%({"status":"need_verifycode"})),
        wx_ok(%({"status":"scaned"})))
      outcome = provider.poll(wx_poll_state)
      outcome.status.verification_required?.should be_true

      accepted = provider.verify("2468", wx_poll_state)
      accepted.status.waiting?.should be_true
      transport.calls.last[0].should eq("https://ilinkai.weixin.qq.com/ilink/bot/get_qrcode_status?qrcode=qr-hex-1&verify_code=2468")
    end

    it "verify_code_blocked → 失败（可重新 begin，不无限重试）" do
      provider, _t = wx_provider(wx_ok(%({"status":"verify_code_blocked"})))
      expect_raises(WX::RegistrationError, /verify_code_blocked/) do
        provider.poll(wx_poll_state)
      end
    end

    it "expired → Expired；未知状态 → RegistrationError" do
      provider, _t = wx_provider(wx_ok(%({"status":"expired"})))
      provider.poll(wx_poll_state).status.expired?.should be_true

      provider2, _t2 = wx_provider(wx_ok(%({"status":"mystery"})))
      expect_raises(WX::RegistrationError, /未知状态/) do
        provider2.poll(wx_poll_state)
      end
    end

    it "scaned_but_redirect 白名单内：切本次轮询主机且 redirect 不写账号" do
      provider, transport = wx_provider(
        wx_ok(%({"status":"scaned_but_redirect","redirect_host":"ilinkai.weixin.qq.com"})),
        wx_ok(%({"status":"wait"})))
      provider.poll(wx_poll_state).status.waiting?.should be_true
      provider.poll(wx_poll_state).status.waiting?.should be_true
      # 后续轮询打 redirect 主机
      transport.calls.last[0].should contain("ilinkai.weixin.qq.com")
      # redirect_host 不写账号：元数据（confirmed 前为空）不含它
      provider.platform_metadata.should be_empty
    end

    it "scaned_but_redirect 非白名单：fail-closed 不发起请求" do
      provider, transport = wx_provider(
        wx_ok(%({"status":"scaned_but_redirect","redirect_host":"evil.example.com"})))
      expect_raises(WX::EndpointNotAllowedError) do
        provider.poll(wx_poll_state)
      end
      transport.calls.size.should eq(1) # 只有一次触发 redirect 的请求，无后续
    end

    it "binded_redirect → BindedRedirectError（提示选择已有账号）" do
      provider, _t = wx_provider(wx_ok(%({"status":"binded_redirect"})))
      expect_raises(WX::BindedRedirectError, /已有账号/) do
        provider.poll(wx_poll_state)
      end
    end
  end

  describe "confirmed" do
    it "齐全 → Authorized：credentials 唯一秘密 bot_token，元数据落 bot_id/api_base_url" do
      provider, _t = wx_provider(wx_ok(confirmed_body))
      outcome = provider.poll(wx_poll_state)
      outcome.status.authorized?.should be_true
      provider.credentials.should eq({"bot_token" => "sec_token"})
      provider.platform_metadata.should eq({
        "bot_id"       => "wxbot@im.bot",
        "api_base_url" => "https://ilinkai.weixin.qq.com",
      })
      provider.creator.should eq("ou_wx_user")
    end

    it "缺任一字段 → RegistrationError，不写半套凭据" do
      provider, _t = wx_provider(wx_ok(%({"status":"confirmed","ilink_bot_id":"wxbot@im.bot"})))
      expect_raises(WX::RegistrationError, /拒绝写半套凭据/) do
        provider.poll(wx_poll_state)
      end
      expect_raises(WXNS::CredentialMissingError) do
        provider.credentials
      end
    end

    it "baseurl 越白名单/非 HTTPS → EndpointNotAllowedError" do
      provider, _t = wx_provider(wx_ok(%({"status":"confirmed","ilink_bot_id":"b@im.bot","bot_token":"t","baseurl":"http://evil.example.com"})))
      expect_raises(WX::EndpointNotAllowedError) do
        provider.poll(wx_poll_state)
      end
    end
  end

  describe "本地策略" do
    it "verify_code 判错回 VerificationRequired（停留计数归状态机）" do
      provider, _t = wx_provider(wx_ok(%({"status":"need_verifycode"})))
      outcome = provider.verify("0000", wx_poll_state)
      outcome.status.verification_required?.should be_true
    end

    it "刷新计数单点在状态机 Attempt（CLI 与 Web 共用）：3 次后转 expired" do
      session = WXNS::Session.new
      a = session.begin_attempt(
        WXNS::BeginResult.new("https://open.weixin.qq.com/qr/x", WX::ATTEMPT_TTL_SECONDS,
          WX::POLL_INTERVAL_SECONDS, "ilinkai.weixin.qq.com"), 1000_i64)
      3.times { |i| session.refresh(a.id, WXNS::BeginResult.new("u#{i}", 60, 1, "ilinkai.weixin.qq.com"), 1000_i64 + i * 10) }
      expect_raises(WXNS::RefreshLimitError) do
        session.refresh(a.id, WXNS::BeginResult.new("u4", 60, 1, "ilinkai.weixin.qq.com"), 2000_i64)
      end
      a.refresh_count.should eq(WXNS::MAX_REFRESHES)
    end
  end
end
