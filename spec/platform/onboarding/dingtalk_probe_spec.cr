# spec-external-ok: 钉钉探测固定端点 api.dingtalk.com 的请求 URL/字段断言需要
# 真实域形状；经录制 transport 回放，零网络（M10.3-WP1 #887）。
require "spec"
require "json"
require "http/headers"
require "../../../src/platform/onboarding/probe"

alias DtProbeNS = Sebas::Platform::Onboarding

class FakeDingtalkProbeTransport < DtProbeNS::DingtalkProbeTransport
  getter calls = [] of String
  getter bodies = [] of String
  getter get_headers = [] of HTTP::Headers

  def initialize(@replies : Array(DtProbeNS::DingtalkProbeReply))
  end

  def post(url : String, body : Hash(String, JSON::Any),
           headers : HTTP::Headers) : DtProbeNS::DingtalkProbeReply
    @calls << "POST #{url}"
    @bodies << body.to_json
    @replies.shift? || DtProbeNS::DingtalkProbeReply.new(500, "{}")
  end

  def get(url : String, headers : HTTP::Headers) : DtProbeNS::DingtalkProbeReply
    @calls << "GET #{url}"
    @get_headers << headers
    @replies.shift? || DtProbeNS::DingtalkProbeReply.new(500, "{}")
  end
end

private def dt_probe_ok(body : String) : DtProbeNS::DingtalkProbeReply
  DtProbeNS::DingtalkProbeReply.new(200, body)
end

private def dt_probe(transport : FakeDingtalkProbeTransport) : DtProbeNS::DingtalkProbe
  DtProbeNS::DingtalkProbe.new(transport)
end

private def dt_creds : Hash(String, String)
  {"client_id" => "ding-app-1", "client_secret" => "sec-ding"}
end

private def dt_probe_responses : Array(DtProbeNS::DingtalkProbeReply)
  [
    dt_probe_ok(%({"accessToken":"tok-secret","expireIn":7200})),
    dt_probe_ok(%({"unionId":"u1","nick":"tester"})),
    dt_probe_ok(%({"endpoint":"wss://wss-api.dingtalk.com/connect","ticket":"ticket-secret"})),
  ]
end

describe Sebas::Platform::Onboarding::DingtalkProbe do
  it "缺 client_id/client_secret 不触网，直接 failed" do
    transport = FakeDingtalkProbeTransport.new([] of DtProbeNS::DingtalkProbeReply)
    result = dt_probe(transport).probe({"client_id" => "only-id"})
    result.verified.should be_false
    result.message.should contain("缺少 client_id 或 client_secret")
    transport.calls.should be_empty
  end

  it "token → users/me → 一次 connections/open；校验请求形状且不泄露秘密" do
    transport = FakeDingtalkProbeTransport.new(dt_probe_responses)
    result = dt_probe(transport).probe(dt_creds)
    result.verified.should be_true
    result.message.should contain("Stream 握手")
    result.message.should_not contain("tok-secret")
    result.message.should_not contain("ticket-secret")
    result.message.should_not contain("sec-ding")

    transport.calls.should eq([
      "POST https://api.dingtalk.com/v1.0/oauth2/accessToken",
      "GET https://api.dingtalk.com/v1.0/contact/users/me",
      "POST https://api.dingtalk.com/v1.0/gateway/connections/open",
    ])
    transport.calls.count(&.includes?("connections/open")).should eq(1)

    token_body = JSON.parse(transport.bodies[0]).as_h
    token_body["appKey"].as_s.should eq("ding-app-1")
    token_body["appSecret"].as_s.should eq("sec-ding")
    transport.get_headers[0]["x-acs-dingtalk-access-token"].should eq("tok-secret")

    open_body = JSON.parse(transport.bodies[1]).as_h
    open_body["clientId"].as_s.should eq("ding-app-1")
    open_body["clientSecret"].as_s.should eq("sec-ding")
    subs = open_body["subscriptions"].as_a
    subs.size.should eq(1)
    subs[0]["topic"].as_s.should eq("/v1.0/im/bot/messages/get")
    subs[0]["type"].as_s.should eq("CALLBACK")
  end

  it "三步任一非 2xx 即 failed，停止后续请求且不回显响应正文" do
    token_fail_transport = FakeDingtalkProbeTransport.new([
      DtProbeNS::DingtalkProbeReply.new(401, %({"error":"tok-secret"})),
    ] of DtProbeNS::DingtalkProbeReply)
    token_fail = dt_probe(token_fail_transport).probe(dt_creds)
    token_fail.verified.should be_false
    token_fail.message.should contain("accessToken 端点 HTTP 401")
    token_fail.message.should_not contain("tok-secret")
    token_fail_transport.calls.size.should eq(1)

    me_fail_transport = FakeDingtalkProbeTransport.new([
      dt_probe_responses[0],
      DtProbeNS::DingtalkProbeReply.new(500, %({"error":"tok-secret"})),
    ] of DtProbeNS::DingtalkProbeReply)
    me_fail = dt_probe(me_fail_transport).probe(dt_creds)
    me_fail.verified.should be_false
    me_fail.message.should contain("users/me 端点 HTTP 500")
    me_fail.message.should_not contain("tok-secret")
    me_fail_transport.calls.size.should eq(2)

    open_fail_transport = FakeDingtalkProbeTransport.new([
      dt_probe_responses[0],
      dt_probe_responses[1],
      DtProbeNS::DingtalkProbeReply.new(503, %({"ticket":"ticket-secret"})),
    ] of DtProbeNS::DingtalkProbeReply)
    open_fail = dt_probe(open_fail_transport).probe(dt_creds)
    open_fail.verified.should be_false
    open_fail.message.should contain("connections/open 端点 HTTP 503")
    open_fail.message.should_not contain("ticket-secret")
    open_fail_transport.calls.size.should eq(3)
  end

  it "缺 accessToken / 非 JSON / 握手缺 endpoint 或 ticket 均为 failed" do
    no_token_transport = FakeDingtalkProbeTransport.new([
      dt_probe_ok(%({"expireIn":7200})),
    ] of DtProbeNS::DingtalkProbeReply)
    no_token = dt_probe(no_token_transport).probe(dt_creds)
    no_token.verified.should be_false
    no_token.message.should contain("缺少 accessToken")
    no_token_transport.calls.size.should eq(1)

    bad_json_transport = FakeDingtalkProbeTransport.new([
      dt_probe_ok("tok-secret-not-json"),
    ] of DtProbeNS::DingtalkProbeReply)
    bad_json = dt_probe(bad_json_transport).probe(dt_creds)
    bad_json.verified.should be_false
    bad_json.message.should contain("不是合法 JSON")
    bad_json.message.should_not contain("tok-secret")

    no_ticket_transport = FakeDingtalkProbeTransport.new([
      dt_probe_responses[0],
      dt_probe_responses[1],
      dt_probe_ok(%({"endpoint":"wss://wss-api.dingtalk.com/connect"})),
    ] of DtProbeNS::DingtalkProbeReply)
    no_ticket = dt_probe(no_ticket_transport).probe(dt_creds)
    no_ticket.verified.should be_false
    no_ticket.message.should contain("缺少 endpoint/ticket")
  end

  it "NetworkProber 路由 dingtalk；缺凭据不触网" do
    default_result = DtProbeNS::NetworkProber.new.probe("dingtalk", nil, {} of String => String)
    default_result.verified.should be_false
    default_result.message.should contain("缺少 client_id 或 client_secret")

    transport = FakeDingtalkProbeTransport.new(dt_probe_responses)
    wired = DtProbeNS::NetworkProber.new(DtProbeNS::DingtalkProbe.new(transport))
    result = wired.probe("dingtalk", nil, dt_creds)
    result.verified.should be_true
    transport.calls.size.should eq(3)
  end
end
