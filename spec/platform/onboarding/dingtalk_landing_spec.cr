# spec-external-ok: 钉钉 Landing 的凭据形状、重复身份与回执断言；使用临时目录、
# 录制 Prober 与自建 vault，零网络（M10.3-WP1 #887）。
require "spec"
require "base64"
require "file_utils"
require "yaml"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"
require "../../../src/platform/onboarding/landing"

alias DtLandNS = Sebas::Platform::Onboarding
alias DtLandConfig = Sebas::Platform::Config

class DingtalkLandingProber < DtLandNS::Prober
  getter calls = 0

  def initialize(@result : DtLandNS::ProbeResult)
  end

  def probe(channel : String, platform : String?,
            credentials : Hash(String, String)) : DtLandNS::ProbeResult
    @calls += 1
    @result
  end
end

private record DingtalkLandingEnv, root : Path, config_path : Path, data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault

private def dingtalk_landing_env(name : String) : DingtalkLandingEnv
  root = Path[Dir.tempdir, "sebas-dingtalk-landing", "#{name}-#{Random::Secure.hex(4)}"]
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
  DingtalkLandingEnv.new(root, config_path, data_dir, vault)
end

private def dingtalk_land_doc(env : DingtalkLandingEnv) : YAML::Any
  YAML.parse(File.read(env.config_path))
end

private def dingtalk_land_accounts(env : DingtalkLandingEnv) : Array(YAML::Any)
  dingtalk_land_doc(env)["channels"]["dingtalk"]["accounts"].as_a
end

private def dingtalk_land_request(account : String = "main",
                                  client_id : String = "ding-app-1",
                                  client_secret : String = "sec-ding",
                                  creator : String? = nil,
                                  credentials : Hash(String, String)? = nil,
                                  account_fields : Hash(String, String) = {} of String => String) : DtLandNS::LandingRequest
  creds = credentials || {"client_id" => client_id, "client_secret" => client_secret}
  DtLandNS::LandingRequest.new(channel: "dingtalk", account_id: account,
    platform: "dingtalk", credentials: creds, creator: creator, agent_id: "main",
    account_fields: account_fields)
end

describe "钉钉 Landing（M10.3-WP1 #887）" do
  it "creator=nil：写两条 vault 引用，不生成绑定，账号无 mode/receive 且回执提示配对" do
    env = dingtalk_landing_env("ok")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.ok("探针通过"))
    receipt = DtLandNS::Landing.new(env.config_path, env.vault, prober)
      .land(dingtalk_land_request)
    receipt.status.should eq(DtLandNS::ReceiptStatus::Accepted)
    receipt.ok?.should be_true
    receipt.notes.any?(&.includes?("尚未配对")).should be_true
    prober.calls.should eq(1)

    text = File.read(env.config_path)
    text.should contain("keyring:dingtalk/main/client_id")
    text.should contain("keyring:dingtalk/main/client_secret")
    text.should contain("client_id: ding-app-1")
    text.should_not contain("sec-ding")
    env.vault.reload!
    env.vault.get("dingtalk", "main", "client_id").should eq("ding-app-1")
    env.vault.get("dingtalk", "main", "client_secret").should eq("sec-ding")

    account = dingtalk_land_accounts(env).first
    account["id"].as_s.should eq("main")
    account["client_id"].as_s.should eq("ding-app-1")
    account["credential_refs"]["client_id"].as_s.should eq("keyring:dingtalk/main/client_id")
    account["credential_refs"]["client_secret"].as_s.should eq("keyring:dingtalk/main/client_secret")
    account["mode"]?.should be_nil
    account["receive"]?.should be_nil
    bindings = dingtalk_land_doc(env)["bindings"].as_a
    bindings.any? { |b| b["channel"].as_s == "dingtalk" }.should be_false
    DtLandConfig::Loader.from_content(text, env.config_path.parent).should_not be_nil
  end

  it "凭据缺字段在写 vault/配置前拒绝" do
    env = dingtalk_landing_env("bad-shape")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.ok)
    before = File.read(env.config_path)
    receipt = DtLandNS::Landing.new(env.config_path, env.vault, prober)
      .land(dingtalk_land_request(credentials: {"client_id" => "ding-app-1"}))
    receipt.status.should eq(DtLandNS::ReceiptStatus::Rejected)
    prober.calls.should eq(0)
    env.vault.reload!
    env.vault.get("dingtalk", "main", "client_id").should be_nil
    env.vault.get("dingtalk", "main", "client_secret").should be_nil
    File.read(env.config_path).should eq(before)
  end

  it "探测失败 → Unverified「已保存、连接未验证」，配置与 vault 保留" do
    env = dingtalk_landing_env("unverified")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.failed("accessToken 端点 HTTP 503"))
    receipt = DtLandNS::Landing.new(env.config_path, env.vault, prober).land(dingtalk_land_request)
    receipt.status.should eq(DtLandNS::ReceiptStatus::Unverified)
    receipt.message.should contain("已保存、连接未验证")
    (receipt.probe || raise "expected probe result").verified.should be_false
    File.read(env.config_path).should contain("keyring:dingtalk/main/client_id")
    env.vault.reload!
    env.vault.get("dingtalk", "main", "client_secret").should eq("sec-ding")
  end

  it "同 client_id 的第二个账号被拒，提示先删除旧账号且不写配置" do
    env = dingtalk_landing_env("dup-client")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.ok)
    landing = DtLandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(dingtalk_land_request(account: "main")).status.should eq(DtLandNS::ReceiptStatus::Accepted)
    before = File.read(env.config_path)
    receipt = landing.land(dingtalk_land_request(account: "other", client_secret: "sec-other"))
    receipt.status.should eq(DtLandNS::ReceiptStatus::Rejected)
    receipt.message.should contain("同一应用")
    receipt.message.should contain("先删除旧账号")
    File.read(env.config_path).should eq(before)
    prober.calls.should eq(1)
  end

  it "同账号同凭据重复落地返回 Duplicate，不重复写与探测" do
    env = dingtalk_landing_env("duplicate")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.ok)
    landing = DtLandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(dingtalk_land_request).status.should eq(DtLandNS::ReceiptStatus::Accepted)
    before = File.read(env.config_path)
    receipt = landing.land(dingtalk_land_request)
    receipt.status.should eq(DtLandNS::ReceiptStatus::Duplicate)
    receipt.ok?.should be_true
    File.read(env.config_path).should eq(before)
    prober.calls.should eq(1)
  end

  it "非法账号 id 在写入前拒绝（与 Setup::ChannelAccount 同口径）" do
    env = dingtalk_landing_env("bad-id")
    prober = DingtalkLandingProber.new(DtLandNS::ProbeResult.ok)
    before = File.read(env.config_path)
    receipt = DtLandNS::Landing.new(env.config_path, env.vault, prober)
      .land(dingtalk_land_request(account: "Bad_ID"))
    receipt.status.should eq(DtLandNS::ReceiptStatus::Rejected)
    receipt.message.should contain("稳定小写标识")
    prober.calls.should eq(0)
    File.read(env.config_path).should eq(before)
  end
end
