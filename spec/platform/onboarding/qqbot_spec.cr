# spec-external-ok: QQ 扫码绑定固定端点 q.qq.com 与白名单/URL 形状断言；
# 全部经录制 Transport 替身回放，绝不发起真实网络请求（#1124）。
require "spec"
require "json"
require "base64"
require "openssl"
require "../../../src/platform/onboarding/qqbot"
require "../../../src/platform/onboarding/flow"

alias QqScanNS = Sebas::Platform::Onboarding
alias QqScan = Sebas::Platform::Onboarding::Qqbot

# 录制替身：支持静态队列回放或 on_request 动态生成响应（用本次请求里的 key 现场加密），
# 绝不发起真实网络请求。
class QqScanFakeTransport < QqScan::Transport
  getter calls = [] of {String, String}
  property? raise_on_poll : Bool = false
  property on_request : Proc(Int32, String, QqScan::HttpResult)? = nil

  def initialize(@responses : Array(QqScan::HttpResult) = [] of QqScan::HttpResult)
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : QqScan::HttpResult
    idx = @calls.size
    @calls << {url, body.to_json}
    if cb = @on_request
      return cb.call(idx, body.to_json)
    end
    if url.ends_with?(QqScan::POLL_RESULT_PATH) && raise_on_poll?
      raise IO::Error.new("simulated connection reset")
    end
    @responses.shift? || QqScan::HttpResult.new(200, %({"retcode":0,"data":{"status":1}}))
  end
end

private def qqs_ok(body : String) : QqScan::HttpResult
  QqScan::HttpResult.new(200, body)
end

private def qqs_create_body(task_id : String = "task-001", retcode : Int32 = 0) : String
  {retcode: retcode, msg: retcode.zero? ? "ok" : "bad", data: {task_id: task_id}}.to_json
end

# 用与平台相同的 AES-256-GCM 格式构造测试密文：base64(iv[12] + ct + tag[16])。
private def qqs_encrypt_secret(secret : String, key_b64 : String, tamper : Bool = false) : String
  key = Base64.decode(key_b64)
  cipher = OpenSSL::Cipher.new("aes-256-gcm")
  cipher.encrypt
  cipher.key = key
  iv = Bytes.new(12, 0x2a_u8)
  cipher.iv = iv
  ct = cipher.update(secret) + cipher.final
  ct[0] = (ct[0] ^ 0xff_u8) if tamper && ct.size > 0
  tag = cipher.gcm_tag
  packed = Bytes.new(iv.size + ct.size + tag.size)
  packed[0, iv.size].copy_from(iv)
  packed[iv.size, ct.size].copy_from(ct)
  packed[iv.size + ct.size, tag.size].copy_from(tag)
  Base64.strict_encode(packed)
end

private def qqs_bound_json(app_id : String, secret : String, key_b64 : String,
                           openid : String? = "user-openid-1", tamper : Bool = false) : String
  enc = qqs_encrypt_secret(secret, key_b64, tamper)
  data = {
    "status"             => JSON::Any.new(2_i64),
    "bot_appid"          => JSON::Any.new(app_id),
    "bot_encrypt_secret" => JSON::Any.new(enc),
  }
  data["user_openid"] = JSON::Any.new(openid) if openid
  {"retcode" => JSON::Any.new(0_i64), "data" => JSON::Any.new(data)}.to_json
end

# begin 一次并返回 (provider, transport, request_key_b64, poll_state)。
private def qqs_begun : {QqScan::Provider, QqScanFakeTransport, String, QqScanNS::PollState}
  transport = QqScanFakeTransport.new([qqs_ok(qqs_create_body("task-001"))])
  provider = QqScan::Provider.new(transport)
  began = provider.begin_authorization(1000_i64)
  key_b64 = JSON.parse(transport.calls.last[1])["key"].as_s
  state = QqScanNS::PollState.new(began.domain, provider.device_code)
  {provider, transport, key_b64, state}
end

describe QqScan do
  it "bind_page_url 编码 task_id、source 与 _wv，默认 source 为空" do
    QqScan.bind_page_url("task 1/2").should eq(
      "https://q.qq.com/qqbot/openclaw/connect.html?task_id=task+1%2F2&source=&_wv=2")
    QqScan.bind_page_url("t1", "thirdparty").should contain("source=thirdparty")
  end

  it "source 含控制字符或参数分隔符即拒，begin 不发起请求" do
    transport = QqScanFakeTransport.new
    expect_raises(QqScan::EndpointNotAllowedError) do
      QqScan::Provider.new(transport, source: "evil&x=1").begin_authorization(0_i64)
    end
    transport.calls.should be_empty
  end

  it "begin 请求体 key 是 32 字节 base64，每次重新生成且清旧凭据与 creator" do
    transport = QqScanFakeTransport.new([
      qqs_ok(qqs_create_body("task-a")),
      qqs_ok(qqs_create_body("task-b")),
    ])
    provider = QqScan::Provider.new(transport)
    b1 = provider.begin_authorization(100_i64)
    b2 = provider.begin_authorization(101_i64)
    b1.expires_in.should eq(600)
    b1.interval.should eq(2)
    b1.domain.should eq("https://q.qq.com")
    b1.verification_url.should contain("task_id=task-a")
    b2.verification_url.should contain("task_id=task-b")

    k1 = Base64.decode(JSON.parse(transport.calls[0][1])["key"].as_s)
    k2 = Base64.decode(JSON.parse(transport.calls[1][1])["key"].as_s)
    k1.size.should eq(32)
    k2.size.should eq(32)
    k1.should_not eq(k2)
    provider.creator.should be_nil
    expect_raises(QqScanNS::CredentialMissingError) { provider.credentials }
    transport.calls.all? { |call| call[0] == "https://q.qq.com/lite/create_bind_task" }.should be_true
  end

  it "create_bind_task 非零 retcode / 非 2xx / 非 JSON 显式失败，错误不含 key" do
    [
      qqs_ok(qqs_create_body("t", retcode: 1001)),
      QqScan::HttpResult.new(503, "upstream down"),
      qqs_ok("not-json"),
    ].each do |resp|
      transport = QqScanFakeTransport.new([resp])
      provider = QqScan::Provider.new(transport)
      ex = expect_raises(QqScan::RegistrationError) { provider.begin_authorization(1_i64) }
      sent_key = JSON.parse(transport.calls.first[1])["key"].as_s
      ex.message.to_s.should_not contain(sent_key)
    end
  end

  it "poll 映射：网络异常/非 JSON/非零 retcode 同间隔重试 Waiting，status=3 回 Expired" do
    t = QqScanFakeTransport.new([
      qqs_ok(qqs_create_body),
      qqs_ok(%({"retcode":500,"data":{"status":1}})),
      qqs_ok("broken"),
      qqs_ok(%({"retcode":0,"data":{"status":3}})),
    ])
    p = QqScan::Provider.new(t)
    b = p.begin_authorization(10_i64)
    st = QqScanNS::PollState.new(b.domain, p.device_code)
    p.poll(st).status.should eq(QqScanNS::PollStatus::Waiting) # retcode 500
    p.poll(st).status.should eq(QqScanNS::PollStatus::Waiting) # 非 JSON
    t.raise_on_poll = true
    p.poll(st).status.should eq(QqScanNS::PollStatus::Waiting) # 连接异常
    t.raise_on_poll = false
    p.poll(st).status.should eq(QqScanNS::PollStatus::Expired)
  end

  it "poll 轮询域被篡改到非白名单主机时 fail-closed 且零新增请求" do
    provider, transport, _, _ = qqs_begun
    before = transport.calls.size
    expect_raises(QqScan::EndpointNotAllowedError) do
      provider.poll(QqScanNS::PollState.new("https://evil.example.com", "task-001"))
    end
    transport.calls.size.should eq(before)
  end

  it "status=2 正确解出 AppSecret：凭据键精确、creator 带 c2c: 前缀、secret 不进请求体" do
    t = QqScanFakeTransport.new
    t.on_request = ->(idx : Int32, _req : String) : QqScan::HttpResult {
      if idx == 0
        qqs_ok(qqs_create_body("task-b"))
      elsif idx == 1
        qqs_ok(%({"retcode":0,"data":{"status":1}}))
      else
        key_b64 = JSON.parse(t.calls[0][1])["key"].as_s
        qqs_ok(qqs_bound_json("102345678", "sec-qq-super-secret", key_b64, openid: "ou_openid_9"))
      end
    }
    p = QqScan::Provider.new(t)
    b = p.begin_authorization(10_i64)
    st = QqScanNS::PollState.new(b.domain, p.device_code)
    p.poll(st).status.should eq(QqScanNS::PollStatus::Waiting)
    p.poll(st).status.should eq(QqScanNS::PollStatus::Authorized)

    p.credentials.keys.sort!.should eq(["app_id", "app_secret"])
    p.credentials["app_id"].should eq("102345678")
    p.credentials["app_secret"].should eq("sec-qq-super-secret")
    p.creator.should eq("c2c:ou_openid_9")
    p.platform_metadata.should be_empty
    # 出站 poll 请求体只含 task_id，不含 key / secret / bot_encrypt_secret
    last_req = t.calls.last[1]
    last_req.should eq(%({"task_id":"task-b"}))
    last_req.should_not contain("sec-qq-super-secret")
  end

  it "bot_appid 为 JSON 数字时兼容转字符串；缺 user_openid 时 creator 为 nil" do
    t = QqScanFakeTransport.new
    t.on_request = ->(idx : Int32, _req : String) : QqScan::HttpResult {
      if idx == 0
        qqs_ok(qqs_create_body("task-num"))
      else
        k = JSON.parse(t.calls[0][1])["key"].as_s
        enc = qqs_encrypt_secret("sec-num", k)
        qqs_ok(%({"retcode":0,"data":{"status":2,"bot_appid":102345678,"bot_encrypt_secret":"#{enc}"}}))
      end
    }
    p = QqScan::Provider.new(t)
    b = p.begin_authorization(1_i64)
    p.poll(QqScanNS::PollState.new(b.domain, p.device_code)).status.should eq(QqScanNS::PollStatus::Authorized)
    p.credentials["app_id"].should eq("102345678")
    p.creator.should be_nil
  end

  it "截断/篡改/错钥解密失败与缺字段抛 RegistrationError 且不泄露秘密、不留半套凭据" do
    ["short", "missing", "wrong_key", "tamper"].each do |mode|
      t = QqScanFakeTransport.new
      t.on_request = ->(idx : Int32, _req : String) : QqScan::HttpResult {
        if idx == 0
          qqs_ok(qqs_create_body("task-x"))
        else
          k = JSON.parse(t.calls[0][1])["key"].as_s
          case mode
          when "short"
            enc = Base64.strict_encode("short")
            qqs_ok(%({"retcode":0,"data":{"status":2,"bot_appid":"123","bot_encrypt_secret":"#{enc}"}}))
          when "missing"
            qqs_ok(%({"retcode":0,"data":{"status":2,"bot_appid":"123"}}))
          else
            other_k = Base64.strict_encode(Bytes.new(32, 0x7f_u8))
            enc = qqs_encrypt_secret("sec-secret-xyz", mode == "wrong_key" ? other_k : k, tamper: mode == "tamper")
            qqs_ok(%({"retcode":0,"data":{"status":2,"bot_appid":"123","bot_encrypt_secret":"#{enc}"}}))
          end
        end
      }
      p = QqScan::Provider.new(t)
      b = p.begin_authorization(1_i64)
      ex = expect_raises(QqScan::RegistrationError) do
        p.poll(QqScanNS::PollState.new(b.domain, p.device_code))
      end
      ex.message.to_s.should_not contain("sec-secret-xyz")
      expect_raises(QqScanNS::CredentialMissingError) { p.credentials }
    end
  end

  it "Flow 全链：begin → waiting → authorized，结果凭据/creator 透传且终端输出无 secret" do
    t = QqScanFakeTransport.new
    t.on_request = ->(idx : Int32, _req : String) : QqScan::HttpResult {
      if idx == 0
        qqs_ok(qqs_create_body("task-flow"))
      elsif idx == 1
        qqs_ok(%({"retcode":0,"data":{"status":1}}))
      else
        k = JSON.parse(t.calls[0][1])["key"].as_s
        qqs_ok(qqs_bound_json("flow-appid", "flow-secret-999", k, openid: "flow-openid"))
      end
    }
    p = QqScan::Provider.new(t)
    clock_now = 1000_i64
    lines = [] of String
    flow = QqScanNS::Flow.new(p, ->(l : String) { lines << l }, interactive: false,
      clock: -> { clock_now }, sleeper: ->(span : Time::Span) { clock_now += span.total_seconds.to_i64 })
    res = flow.run
    res.status.should eq(QqScanNS::FlowStatus::Authorized)
    res.credentials["app_id"].should eq("flow-appid")
    res.credentials["app_secret"].should eq("flow-secret-999")
    res.creator.should eq("c2c:flow-openid")
    joined = lines.join("\n")
    joined.should_not contain("flow-secret-999")
    joined.should_not contain("bot_encrypt_secret")
  end
end
