# spec-external-ok: QQ 探测 HTTP 方法/端点/WSS 主机断言，全部替身零网络。
require "spec"
require "json"
require "../../../src/platform/onboarding/probe"

alias QqProbeNS = Sebas::Platform::Onboarding

class QqProbeRecordingTransport < Sebas::Channels::Qqbot::Transport::ApiTransport
  record Call, verb : String, url : String, body : String?, token : String?

  getter calls = [] of Call

  def initialize(@token_response : Sebas::Channels::Qqbot::Transport::HttpResult,
                 @gateway_response : Sebas::Channels::Qqbot::Transport::HttpResult)
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                token : String?, timeout_s : Int32) : Sebas::Channels::Qqbot::Transport::HttpResult
    @calls << Call.new("POST", url, body.to_json, token)
    @token_response
  end

  def get_json(url : String, token : String?,
               timeout_s : Int32) : Sebas::Channels::Qqbot::Transport::HttpResult
    @calls << Call.new("GET", url, nil, token)
    @gateway_response
  end
end

private def qq_probe_with(token_body : String, gateway_status : Int32, gateway_body : String)
  transport = QqProbeRecordingTransport.new(
    Sebas::Channels::Qqbot::Transport::HttpResult.new(200, token_body),
    Sebas::Channels::Qqbot::Transport::HttpResult.new(gateway_status, gateway_body))
  prober = QqProbeNS::NetworkProber.new(qqbot_transport: transport)
  {prober.probe("qqbot", nil, {"app_id" => "app1", "app_secret" => "sec"}), transport}
end

describe QqProbeNS::NetworkProber do
  describe "qqbot 探测（getAppAccessToken → GET /gateway）" do
    it "GET /gateway 带 Bearer token，WSS 主机在白名单即通过" do
      result, transport = qq_probe_with(
        %({"access_token":"tok_1","expires_in":"7200"}),
        200, %({"url":"wss://api.sgroup.qq.com/ws"}))

      result.verified.should be_true
      transport.calls.size.should eq(2)
      transport.calls[0].verb.should eq("POST")
      transport.calls[0].url.should eq("https://api.bot.qq.com/app/getAppAccessToken")
      transport.calls[0].token.should be_nil
      transport.calls[1].verb.should eq("GET")
      transport.calls[1].url.should eq("https://api.bot.qq.com/gateway")
      transport.calls[1].token.should eq("tok_1")
    end

    it "gateway 返回 405 时报未验证且原样带状态码" do
      result, _transport = qq_probe_with(
        %({"access_token":"tok_1"}),
        405, %({"message":"请求方法非法","code":10006}))

      result.verified.should be_false
      result.message.should eq("gateway HTTP 405")
    end

    it "gateway 2xx 但 url 非官方 WSS 主机或缺失时不算通过" do
      evil, _ = qq_probe_with(%({"access_token":"tok_1"}), 200,
        %({"url":"wss://evil.example/ws"}))
      evil.verified.should be_false
      evil.message.should contain("WSS 主机不在白名单")

      plain, _ = qq_probe_with(%({"access_token":"tok_1"}), 200,
        %({"url":"http://api.sgroup.qq.com/ws"}))
      plain.verified.should be_false

      missing, _ = qq_probe_with(%({"access_token":"tok_1"}), 200, %({"code":0}))
      missing.verified.should be_false
      missing.message.should contain("缺少 url")
    end
  end
end
