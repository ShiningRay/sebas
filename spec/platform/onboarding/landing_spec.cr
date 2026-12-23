# spec-external-ok: 含真实平台域形状断言（lark accounts.feishu.cn 与 weixin ilinkai.weixin.qq.com），零请求（#855/#877）。
require "spec"
require "base64"
require "file_utils"
require "yaml"
require "../../../src/platform/keys/win_credential_manager"
require "../../../src/platform/setup/session"
require "../../../src/platform/onboarding/landing"

alias LandNS = Sebas::Platform::Onboarding

class FakeLandingProber < LandNS::Prober
  getter calls = 0

  def initialize(@result : LandNS::ProbeResult)
  end

  def probe(channel : String, platform : String?, credentials : Hash(String, String)) : LandNS::ProbeResult
    @calls += 1
    @result
  end
end

class ExplodingLandingVault < ::Sebas::Platform::Keys::EncryptedFileVault
  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    raise ::Sebas::Platform::Keys::VaultError.new("simulated vault failure")
  end
end

private record LandingEnv, root : Path, config_path : Path, data_dir : Path,
  vault : ::Sebas::Platform::Keys::EncryptedFileVault

# 用既有 Setup 事务建立一份合法的最小配置（provider+凭据+agent+tui binding）。
private def landing_env(name : String) : LandingEnv
  root = Path[Dir.tempdir, "sebas-landing", "#{name}-#{Random::Secure.hex(4)}"]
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
  LandingEnv.new(root, config_path, data_dir, vault)
end

private def landing_doc(env : LandingEnv) : YAML::Any
  YAML.parse(File.read(env.config_path))
end

private def landing_accounts(env : LandingEnv, channel : String) : Array(YAML::Any)
  landing_doc(env)["channels"][channel]["accounts"].as_a
end

private def landing_bindings(env : LandingEnv) : Array(YAML::Any)
  landing_doc(env)["bindings"].as_a
end

private def landing_request(channel : String = "lark", account : String = "team",
                            creator : String? = "ou_scan", platform : String? = nil,
                            agent : String = "main",
                            credentials : Hash(String, String)? = nil,
                            account_fields : Hash(String, String) = {} of String => String) : LandNS::LandingRequest
  creds = credentials || (channel == "lark" ? {"app_id" => "cli_a1", "app_secret" => "sec_lark"} : {"bot_id" => "bot-1", "aibot_secret" => "sec_wc"})
  plat = platform || (channel == "lark" ? "feishu.cn" : "wecom")
  LandNS::LandingRequest.new(channel: channel, account_id: account, platform: plat,
    credentials: creds, creator: creator, agent_id: agent, account_fields: account_fields)
end

describe LandNS::Landing do
  it "lark 扫码落地：写 keyring 引用、vault 密文、绑定并发起探测" do
    env = landing_env("lark-ok")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober).land(landing_request)
    receipt.status.should eq(LandNS::ReceiptStatus::Accepted)
    receipt.ok?.should be_true
    receipt.summary_line.should contain("lark/team")
    prober.calls.should eq(1)
    text = File.read(env.config_path)
    text.should contain("keyring:lark/team/app_id")
    text.should contain("keyring:lark/team/app_secret")
    text.should_not contain("sec_lark")
    env.vault.reload!
    env.vault.get("lark", "team", "app_id").should eq("cli_a1")
    env.vault.get("lark", "team", "app_secret").should eq("sec_lark")
    accounts = landing_accounts(env, "lark")
    accounts.size.should eq(1)
    accounts[0]["id"].as_s.should eq("team")
    accounts[0]["platform"].as_s.should eq("feishu.cn")
    accounts[0]["receive"].as_s.should eq("ws-longconn")
    refs = accounts[0]["credential_refs"].as_h
    refs["app_id"].as_s.should eq("keyring:lark/team/app_id")
    refs["app_secret"].as_s.should eq("keyring:lark/team/app_secret")
    landing_bindings(env).any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team" &&
        b["peer"].as_s == "ou_scan" && b["agent"].as_s == "main"
    end.should be_true
    loaded = ::Sebas::Platform::Config::Loader.from_content(text, env.config_path.parent)
    loaded.should_not be_nil
  end

  it "wecom aibot 扫码落地：platform wecom、aibot-longconn 与 bot_id/aibot_secret 引用" do
    env = landing_env("wecom-ok")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok("aibot 已订阅"))
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober)
      .land(landing_request(channel: "wecom", account: "bot-1", creator: "zhangsan"))
    receipt.status.should eq(LandNS::ReceiptStatus::Accepted)
    env.vault.reload!
    env.vault.get("wecom", "bot-1", "bot_id").should eq("bot-1")
    env.vault.get("wecom", "bot-1", "aibot_secret").should eq("sec_wc")
    account = landing_accounts(env, "wecom")[0]
    account["mode"].as_s.should eq("aibot-longconn")
    account["credential_refs"]["bot_id"].as_s.should eq("keyring:wecom/bot-1/bot_id")
    landing_bindings(env).any? do |b|
      b["channel"].as_s == "wecom" && b["peer"].as_s == "zhangsan" && b["agent"].as_s == "main"
    end.should be_true
  end

  it "探测失败回执含已保存连接未验证并保留账号" do
    env = landing_env("probe-fail")
    prober = FakeLandingProber.new(LandNS::ProbeResult.failed("invalid app secret"))
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober).land(landing_request)
    receipt.status.should eq(LandNS::ReceiptStatus::Unverified)
    receipt.ok?.should be_true
    receipt.message.should contain("已保存、连接未验证")
    (receipt.probe || raise "expected probe result").verified.should be_false
    File.read(env.config_path).should contain("lark/team/app_id")
    env.vault.reload!
    env.vault.get("lark", "team", "app_id").should eq("cli_a1")
  end

  it "未返回创建者标识：不放行任何发送者并给出提示" do
    env = landing_env("no-creator")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober).land(landing_request(creator: nil))
    receipt.status.should eq(LandNS::ReceiptStatus::Accepted)
    receipt.notes.any?(&.includes?("未返回创建者标识")).should be_true
    landing_bindings(env).any? do |b|
      b["channel"].as_s == "lark" && b["account"].as_s == "team"
    end.should be_false
  end

  it "相同账号与凭据重复落地返回 Duplicate 且不写文件" do
    env = landing_env("dup")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    landing = LandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(landing_request).status.should eq(LandNS::ReceiptStatus::Accepted)
    before = File.read(env.config_path)
    receipt = landing.land(landing_request)
    receipt.status.should eq(LandNS::ReceiptStatus::Duplicate)
    receipt.ok?.should be_true
    File.read(env.config_path).should eq(before)
    prober.calls.should eq(1)
  end

  it "同账号不同凭据返回 Rejected 并提示先删除旧账号" do
    env = landing_env("conflict")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    landing = LandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(landing_request).status.should eq(LandNS::ReceiptStatus::Accepted)
    before = File.read(env.config_path)
    changed = landing_request(credentials: {"app_id" => "cli_a1", "app_secret" => "sec_new"})
    receipt = landing.land(changed)
    receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
    receipt.message.should contain("先删除")
    receipt.message.should contain("team")
    File.read(env.config_path).should eq(before)
    prober.calls.should eq(1)
  end

  it "同账号异凭据可显式 overwrite 覆盖；同一应用仍不得占另一个账号" do
    env = landing_env("overwrite")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    landing = LandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(landing_request).status.should eq(LandNS::ReceiptStatus::Accepted)

    changed = landing_request(credentials: {"app_id" => "cli_a1", "app_secret" => "sec_new"})
    conflict = landing.land(changed)
    conflict.status.should eq(LandNS::ReceiptStatus::Rejected)
    conflict.overwrite_conflict?.should be_true

    overwritten = landing.land(changed, overwrite: true)
    overwritten.status.should eq(LandNS::ReceiptStatus::Accepted)
    overwritten.notes.any?(&.includes?("已覆盖原有账号 lark/team")).should be_true
    landing_accounts(env, "lark").size.should eq(1)
    env.vault.reload!
    env.vault.get("lark", "team", "app_secret").should eq("sec_new")

    other = landing_request(account: "other", creator: "ou_other")
    blocked = landing.land(other, overwrite: true)
    blocked.status.should eq(LandNS::ReceiptStatus::Rejected)
    blocked.message.should contain("同一应用")
  end

  it "同 app_id 已绑定其他账号时拒绝" do
    env = landing_env("app-dup")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    landing = LandNS::Landing.new(env.config_path, env.vault, prober)
    landing.land(landing_request(account: "team-a")).status.should eq(LandNS::ReceiptStatus::Accepted)
    receipt = landing.land(landing_request(account: "team-b"))
    receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
    receipt.message.should contain("同一应用")
  end

  it "凭据缺失在写 vault 前拒绝" do
    env = landing_env("bad-shape")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    landing = LandNS::Landing.new(env.config_path, env.vault, prober)
    before = File.read(env.config_path)
    receipt = landing.land(landing_request(credentials: {"app_id" => "cli_a2"}))
    receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
    env.vault.reload!
    env.vault.get("lark", "team", "app_id").should be_nil
    File.read(env.config_path).should eq(before)
    prober.calls.should eq(0)
  end

  it "不支持的渠道在写入前拒绝" do
    env = landing_env("bad-channel")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober).land(landing_request(channel: "email"))
    receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
    prober.calls.should eq(0)
  end

  it "配置发布失败时回滚已写入的 vault 条目" do
    env = landing_env("config-fail")
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    hooks = ::Sebas::Platform::Setup::Transaction::Hooks.new(at: ->(step : String) {
      raise "simulated config publish failure" if step == "after_vault_write"
      nil
    })
    receipt = LandNS::Landing.new(env.config_path, env.vault, prober, hooks).land(landing_request)
    receipt.status.should eq(LandNS::ReceiptStatus::Failed)
    receipt.ok?.should be_false
    env.vault.reload!
    env.vault.get("lark", "team", "app_id").should be_nil
    env.vault.get("lark", "team", "app_secret").should be_nil
    File.read(env.config_path).should_not contain("lark/team")
    prober.calls.should eq(0)
  end

  it "vault 写入失败时不残留条目、配置未变" do
    env = landing_env("vault-fail")
    key = Base64.decode(File.read(env.data_dir / "master.key").strip)
    vault = ExplodingLandingVault.new(env.vault.file, key)
    prober = FakeLandingProber.new(LandNS::ProbeResult.ok)
    receipt = LandNS::Landing.new(env.config_path, vault, prober).land(landing_request)
    receipt.status.should eq(LandNS::ReceiptStatus::Failed)
    receipt.message.should contain("回滚")
    env.vault.reload!
    env.vault.get("lark", "team", "app_id").should be_nil
    File.read(env.config_path).should_not contain("lark/team")
  end

  describe "账号字段与 binded_redirect（M10.2-WP1 #875）" do
    it "lark/wecom 白名单为空集：account_fields 非空整单拒绝（不作透传口）" do
      env = landing_env("fields-a")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.ok))
      request = landing_request(account_fields: {"wxid" => "wx_abc"})
      receipt = landing.land(request)
      receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
      receipt.message.should contain("不在渠道 lark 的可登记字段内")
    end

    it "account_fields 空值拒绝" do
      env = landing_env("fields-b")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.ok))
      request = landing_request(account_fields: {"nickname" => "  "})
      receipt = landing.land(request)
      receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
      receipt.message.should contain("账号字段含空值")
    end

    it "account_fields 缺省空：lark/wecom 行为与既有 spec 完全一致" do
      env = landing_env("fields-c")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.ok))
      receipt = landing.land(landing_request)
      receipt.status.should eq(LandNS::ReceiptStatus::Accepted)
      receipt.message.should contain("accepted")
    end

    it "binded_redirect 判定入口：恰一 duplicate，零/多 ambiguous，不猜测身份" do
      one = LandNS::Landing.binded_redirect(["acct-a"])
      one.duplicate?.should be_true
      one.account_id.should eq("acct-a")

      zero = LandNS::Landing.binded_redirect([] of String)
      zero.duplicate?.should be_false
      zero.account_id.should be_nil

      many = LandNS::Landing.binded_redirect(["acct-a", "acct-b"])
      many.duplicate?.should be_false
      many.account_id.should be_nil # 不猜测：多候选不做选择
    end
  end

  describe "weixin 落地（M10.2-WP3 #877）" do
    it "白名单两键 account_fields + bot_token 凭据 → Accepted，配置含结构字段与引用" do
      env = landing_env("wx-ok")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.ok))
      request = landing_request("weixin", "personal", nil, nil, "main",
        {"bot_token" => "sec_wx"},
        {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"})
      receipt = landing.land(request)
      receipt.status.should eq(LandNS::ReceiptStatus::Accepted)
      config = File.read(env.config_path)
      config.should contain("bot_id: wxbot@im.bot")
      config.should contain("api_base_url: https://ilinkai.weixin.qq.com")
      config.should contain("bot_token: keyring:weixin/personal/bot_token")
      config.should_not contain("sec_wx") # 秘密只进 vault
      env.vault.reload!
      env.vault.get("weixin", "personal", "bot_token").should eq("sec_wx")
    end

    it "weixin 未知 account_fields 键 → 整单拒绝" do
      env = landing_env("wx-badfield")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.ok))
      request = landing_request("weixin", "personal", nil, nil, "main",
        {"bot_token" => "sec_wx"}, {"nickname" => "x"})
      receipt = landing.land(request)
      receipt.status.should eq(LandNS::ReceiptStatus::Rejected)
      receipt.message.should contain("不在渠道 weixin 的可登记字段内")
    end

    it "探测失败 → Unverified（已保存、连接未验证），不报 accepted" do
      env = landing_env("wx-unverified")
      landing = LandNS::Landing.new(env.config_path, env.vault,
        prober: FakeLandingProber.new(LandNS::ProbeResult.failed("getconfig HTTP 503")))
      request = landing_request("weixin", "personal", nil, nil, "main",
        {"bot_token" => "sec_wx"},
        {"bot_id" => "wxbot@im.bot", "api_base_url" => "https://ilinkai.weixin.qq.com"})
      receipt = landing.land(request)
      receipt.status.should eq(LandNS::ReceiptStatus::Unverified)
      receipt.message.should contain("已保存、连接未验证")
    end

    it "NetworkProber 缺 bot_token：不做连接验证直接 failed（不触网）" do
      result = LandNS::NetworkProber.new.probe("weixin", nil, {} of String => String)
      result.verified.should be_false
      result.message.should contain("缺少 bot_token")
    end
  end
end
