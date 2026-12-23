# spec-external-ok: QQ 扫码落地（Landing / AccountsQr / OnboardingService）集成断言；
# 全部使用临时目录、自建 vault、假 Transport 与假 Prober，零网络（#1124）。
require "spec"
require "json"
require "yaml"
require "file_utils"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"
require "../../../src/platform/onboarding/landing"
require "../../../src/platform/onboarding/accounts_qr"
require "../../../src/platform/setup/wizard"
require "../../../src/admin/service/onboarding"

alias QqLandNS = Sebas::Platform::Onboarding
alias QqLand = Sebas::Platform::Onboarding::Qqbot
alias QqLandConfig = Sebas::Platform::Config
alias QqLandSvc = Sebas::Admin::Service::OnboardingService

class QqLandProber < QqLandNS::Prober
  getter calls = 0

  def initialize(@result : QqLandNS::ProbeResult)
  end

  def probe(channel : String, platform : String?,
            credentials : Hash(String, String)) : QqLandNS::ProbeResult
    @calls += 1
    @result
  end
end

# 模拟官方平台录制的 transport：create 给任务，poll 第一次 waiting、第二次按 key 加密回 AppSecret。
class QqLandTransport < QqLand::Transport
  getter app_id : String
  getter secret : String
  getter openid : String?

  def initialize(@app_id : String, @secret : String, @openid : String? = "qq-user-openid-1")
  end

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : QqLand::HttpResult
    if url.ends_with?(QqLand::CREATE_TASK_PATH)
      @last_key_b64 = body["key"].as_s
      @poll_count = 0
      QqLand::HttpResult.new(200, {retcode: 0, data: {task_id: "qq-task-#{@app_id}"}}.to_json)
    elsif (@poll_count += 1) == 1
      QqLand::HttpResult.new(200, %({"retcode":0,"data":{"status":1}}))
    else
      key_b64 = @last_key_b64 || raise "create before poll"
      enc = encrypt_with_key(@secret, key_b64)
      data = {
        "status"             => JSON::Any.new(2_i64),
        "bot_appid"          => JSON::Any.new(@app_id),
        "bot_encrypt_secret" => JSON::Any.new(enc),
      }
      if oid = @openid
        data["user_openid"] = JSON::Any.new(oid)
      end
      QqLand::HttpResult.new(200, {"retcode" => JSON::Any.new(0_i64), "data" => JSON::Any.new(data)}.to_json)
    end
  end

  @last_key_b64 : String? = nil
  @poll_count : Int32 = 0

  private def encrypt_with_key(secret : String, key_b64 : String) : String
    cipher = OpenSSL::Cipher.new("aes-256-gcm")
    cipher.encrypt
    cipher.key = Base64.decode(key_b64)
    iv = Bytes.new(12, 0x11_u8)
    cipher.iv = iv
    ct = cipher.update(secret) + cipher.final
    tag = cipher.gcm_tag
    packed = Bytes.new(iv.size + ct.size + tag.size)
    packed[0, iv.size].copy_from(iv)
    packed[iv.size, ct.size].copy_from(ct)
    packed[iv.size + ct.size, tag.size].copy_from(tag)
    Base64.strict_encode(packed)
  end
end

private record QqLandEnv, root : Path, config_path : Path, data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault

private def qql_env(name : String) : QqLandEnv
  root = Path[Dir.tempdir, "sebas-qq-landing", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(root)
  Dir.mkdir_p(root)
  config_path = root / "cfg" / "config.yaml"
  data_dir = root / "data"
  vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(data_dir / "secrets.vault", nil)
  answers = ::Sebas::Platform::Setup::Answers.new(
    provider_id: "deepseek", model: "deepseek-chat",
    channels: [] of ::Sebas::Platform::Setup::ChannelAccount).with_credential("sk-provider")
  outcome = ::Sebas::Platform::Setup::Transaction.open(config_path, data_dir, vault).commit(answers)
  raise "base config commit failed: #{outcome.errors}" unless outcome.ready
  QqLandEnv.new(root, config_path, data_dir, vault)
end

private def qql_request(account : String = "main", app_id : String = "102345678",
                        secret : String = "sec-qq-landing", creator : String? = "c2c:ou_scanner") : QqLandNS::LandingRequest
  QqLandNS::LandingRequest.new(channel: "qqbot", account_id: account,
    platform: "q.qq.com", credentials: {"app_id" => app_id, "app_secret" => secret},
    creator: creator, agent_id: "main")
end

describe "QQ 扫码绑定 Landing 与入口集成（#1124）" do
  it "Landing 写顶层 app_id + 两条 credential_refs + vault + c2c 绑定，明文 secret 不进 YAML" do
    env = qql_env("landing-ok")
    begin
      prober = QqLandProber.new(QqLandNS::ProbeResult.ok("探针通过"))
      receipt = QqLandNS::Landing.new(env.config_path, env.vault, prober)
        .land(qql_request)
      receipt.status.should eq(QqLandNS::ReceiptStatus::Accepted)
      prober.calls.should eq(1)

      text = File.read(env.config_path)
      text.should_not contain("sec-qq-landing")
      doc = YAML.parse(text)
      acc = doc["channels"]["qqbot"]["accounts"][0]
      acc["app_id"].as_s.should eq("102345678")
      acc["credential_refs"]["app_id"].as_s.should eq("keyring:qqbot/main/app_id")
      acc["credential_refs"]["app_secret"].as_s.should eq("keyring:qqbot/main/app_secret")
      acc["mode"]?.should be_nil
      acc["receive"]?.should be_nil

      env.vault.reload!
      env.vault.get("qqbot", "main", "app_id").should eq("102345678")
      env.vault.get("qqbot", "main", "app_secret").should eq("sec-qq-landing")

      binding = doc["bindings"].as_a.find { |b| b["channel"].as_s == "qqbot" }
      binding.should_not be_nil
      binding.try(&.["peer"].as_s).should eq("c2c:ou_scanner")
      binding.try(&.["agent"].as_s).should eq("main")

      QqLandConfig::Loader.from_content(text, env.config_path.parent).should_not be_nil
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "creator 为 nil（平台未返回 user_openid）时不写访问绑定并给出提示，消息仍 fail-closed" do
    env = qql_env("no-creator")
    begin
      prober = QqLandProber.new(QqLandNS::ProbeResult.ok)
      receipt = QqLandNS::Landing.new(env.config_path, env.vault, prober)
        .land(qql_request(creator: nil))
      receipt.ok?.should be_true
      receipt.notes.any?(&.includes?("未自动生成访问绑定")).should be_true
      doc = YAML.parse(File.read(env.config_path))
      doc["bindings"].as_a.any? { |b| b["channel"].as_s == "qqbot" }.should be_false
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "跨账号同 app_id 查重生效：第二个账号 Rejected，原配置不动" do
    env = qql_env("dup-appid")
    begin
      prober = QqLandProber.new(QqLandNS::ProbeResult.ok)
      landing = QqLandNS::Landing.new(env.config_path, env.vault, prober)
      landing.land(qql_request(account: "main")).ok?.should be_true
      before = File.read(env.config_path)
      second = landing.land(qql_request(account: "other", secret: "sec-other-secret"))
      second.status.should eq(QqLandNS::ReceiptStatus::Rejected)
      second.message.should contain("同一应用")
      File.read(env.config_path).should eq(before)
      prober.calls.should eq(1)
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "accounts create --qr qqbot/main 本地 Flow 走通全链并落盘（假 Transport 零网络）" do
    env = qql_env("cli-qr")
    begin
      provider = QqLand::Provider.new(QqLandTransport.new("109876543", "sec-cli-qr-secret", "ou_cli_user"))
      prober = QqLandProber.new(QqLandNS::ProbeResult.ok)
      output = IO::Memory.new
      code = QqLandNS::AccountsQr.run(["--qr", "qqbot/cliacc", "--agent", "main"],
        env.data_dir, env.config_path, stdout: output,
        provider_factory: ->(_c : String) { provider.as(QqLandNS::Provider?) },
        prober: prober)
      code.should eq(0)
      out_text = output.to_s
      out_text.should contain("connect.html")
      out_text.should_not contain("sec-cli-qr-secret")
      out_text.should_not contain("网页创建，拿到 AppID/AppSecret 后在这里手工配置")

      text = File.read(env.config_path)
      text.should_not contain("sec-cli-qr-secret")
      doc = YAML.parse(text)
      accs = doc["channels"]["qqbot"]["accounts"].as_a
      target = accs.find { |a| a["id"].as_s == "cliacc" }
      target.should_not be_nil
      target.try(&.["app_id"].as_s).should eq("109876543")
      doc["bindings"].as_a.any? { |b| b["channel"].as_s == "qqbot" && b["peer"].as_s == "c2c:ou_cli_user" }.should be_true
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "OnboardingService begin/poll 对接 QQ：凭据不出网关回执，落地后触发 reload" do
    env = qql_env("svc-qr")
    begin
      vault = ::Sebas::Platform::Keys::EncryptedFileVault.open(env.data_dir / "secrets.vault", nil)
      reload_calls = [] of String
      reload = ->(text : String) {
        reload_calls << text
        QqLandConfig::ReloadResult.new(accepted: true, errors: [] of String,
          restart_required: [] of String, degraded: [] of String)
      }
      provider = QqLand::Provider.new(QqLandTransport.new("10555000", "sec-svc-qq-secret", "ou_svc_user"))
      svc = QqLandSvc.new(env.config_path, env.data_dir, vault, reload,
        QqLandProber.new(QqLandNS::ProbeResult.ok),
        ->(_c : String) { provider.as(QqLandNS::Provider?) },
        nil, -> { "attempt-qq-1" })

      began = svc.begin_session(JSON.parse(%({"channel":"qqbot","account_id":"webqq","agent_id":"main"})))
      began.ok?.should be_true
      payload = began.payload || raise "expected begin payload"
      payload["interval"].as_i.should eq(2)
      payload["verification_url"].as_s.should contain("task_id=qq-task-10555000")
      payload["qr_matrix"].as_a.size.should be > 0

      p1 = svc.poll(JSON.parse(%({"attempt_id":"attempt-qq-1"})))
      (p1.payload || raise "expected poll payload")["status"].as_s.should eq("waiting")
      p2 = svc.poll(JSON.parse(%({"attempt_id":"attempt-qq-1"})))
      body = p2.payload || raise "expected land payload"
      body["status"].as_s.should eq("accepted")
      body.to_json.should_not contain("sec-svc-qq-secret")
      reload_calls.size.should eq(1)
      reload_calls.first.should contain("app_id")
    ensure
      FileUtils.rm_rf(env.root)
    end
  end

  it "examples/qqbot-bot.yaml 含非空顶层 app_id 且通过 Loader 的 qqbot 校验（防回归）" do
    yaml = File.read("examples/qqbot-bot.yaml")
    cfg = QqLandConfig::Config.from_yaml(yaml)
    qq = cfg.channels.qqbot || raise "expected qqbot channel"
    acc = qq.accounts.first
    acc.app_id.strip.should_not be_empty
    errors = QqLandConfig::Loader.validate(cfg).select(&.includes?("qqbot"))
    errors.should be_empty
  end

  it "setup 向导 QR_CHANNELS 包含 qqbot，既有非白名单渠道不受影响" do
    ::Sebas::Platform::Setup::Wizard::QR_CHANNELS.should contain("qqbot")
    QqLandSvc::SUPPORTED_CHANNELS.should contain("qqbot")
  end
end
