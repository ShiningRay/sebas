require "spec"
require "file_utils"
require "../../../src/platform/setup/document"
require "../../../src/platform/setup/answers"
require "../../../src/platform/config/loader"

private def channel_config_dir
  dir = File.join(Dir.tempdir, "sebas-channel-config-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  dir
end

# 向导写出的 YAML 必须自己过 Loader——否则会产出「保存成功但起不来」的配置，
# 这是 #560 要堵的那类失败，#818 补上 wecom 两种形态。
private def channel_config_load(dir : String, answers : Sebas::Platform::Setup::Answers)
  yaml = Sebas::Platform::Setup::Document.new(Path[dir], "").merge(answers).yaml
  path = Path[dir, "config.yaml"]
  File.write(path, yaml)
  # persona 由事务另行发布（§3.4）；本用例只验渠道段，故手工补上。
  Dir.mkdir_p(File.join(dir, "agents", "main"))
  File.write(File.join(dir, "agents", "main", "SOUL.md"), "test persona\n")
  {yaml, Sebas::Platform::Config::Loader.load(path, Path[dir])}
end

private def channel_config_answers(account : Sebas::Platform::Setup::ChannelAccount)
  Sebas::Platform::Setup::Answers.new(
    provider_id: "deepseek", model: "deepseek-chat", channels: [account])
end

private WECOM_AES_KEY = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq"

describe "Setup 渠道账号与 Loader 联调口径" do
  it "生成的 email 账号凭引用通过 Loader 校验" do
    dir = channel_config_dir
    begin
      account = Sebas::Platform::Setup::ChannelAccount.new("email", "ops",
        {"platform" => "imap.example.com"})
        .with_credential("user", "ops@example.com")
        .with_credential("password", "hunter2")
      yaml, config = channel_config_load(dir, channel_config_answers(account))
      yaml.should_not contain("hunter2")
      yaml.should contain("keyring:email/ops/password")
      config.channels.email.should_not be_nil
      accounts = config.channels.email.try(&.accounts) || [] of Sebas::Platform::Config::EmailAccount
      accounts.map(&.id).should eq(["ops"])
      accounts.first.platform.should eq("imap.example.com")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # #818 现象 1：app-callback 需要第 5 项凭据 `secret`。
  it "生成的 wecom app-callback 账号含 secret 并通过 Loader" do
    dir = channel_config_dir
    begin
      account = Sebas::Platform::Setup::ChannelAccount.new("wecom", "corp",
        {"mode" => "app-callback", "callback_path" => "/msg"})
      {"corpid" => "c1", "agentid" => "1000002", "token" => "callb-token-xyz",
       "aes_key" => WECOM_AES_KEY, "secret" => "corp-secret-xyz"}.each do |name, value|
        account = account.with_credential(name, value)
      end
      account.missing.should be_empty

      yaml, config = channel_config_load(dir, channel_config_answers(account))
      yaml.should_not contain("corp-secret-xyz")
      yaml.should_not contain("callb-token-xyz")
      yaml.should contain("keyring:wecom/corp/secret")
      accounts = config.channels.wecom.try(&.accounts) || [] of Sebas::Platform::Config::WecomAccount
      accounts.map(&.id).should eq(["corp"])
      accounts.first.mode.should eq("app-callback")
      accounts.first.callback_path.should eq("/msg")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  # #818 现象 2：aibot-longconn 只要 corpid + aibot_secret，且不应被问 callback_path。
  it "生成的 wecom aibot 账号只带 corpid/aibot_secret 并通过 Loader" do
    dir = channel_config_dir
    begin
      account = Sebas::Platform::Setup::ChannelAccount.new("wecom", "corp-bot",
        {"mode" => "aibot-longconn"})
        .with_credential("corpid", "c1")
        .with_credential("aibot_secret", "bot-secret")
      account.missing.should be_empty
      account.required_fields.should_not contain("callback_path")

      yaml, config = channel_config_load(dir, channel_config_answers(account))
      yaml.should_not contain("bot-secret")
      yaml.should contain("keyring:wecom/corp-bot/aibot_secret")
      config.channels.wecom.try(&.accounts.first.mode).should eq("aibot-longconn")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "aibot 账号漏填 aibot_secret 时 missing 指出该项" do
    account = Sebas::Platform::Setup::ChannelAccount.new("wecom", "corp-bot",
      {"mode" => "aibot-longconn"})
      .with_credential("corpid", "c1")
    account.missing.should eq(["wecom:corp-bot.credential_refs.aibot_secret is required"])
  end

  it "app-callback 未显式给 mode 时按渠道默认分流凭据" do
    Sebas::Platform::Setup.required_credentials("wecom")
      .should eq(%w[corpid agentid token aes_key secret])
    Sebas::Platform::Setup.required_credentials("wecom", {"mode" => "aibot-longconn"})
      .should eq(%w[corpid aibot_secret])
  end

  it "lark platform 默认值只有 CHANNEL_DEFAULTS 一处来源" do
    Sebas::Platform::Setup::CHANNEL_DEFAULTS[{"lark", "platform"}].should eq("feishu.cn")
  end

  # 换 mode 不能让已存的引用静默消失：序列化「给什么写什么」，必填由 missing 判定。
  it "切换 mode 后仍保留两种形态已填的引用" do
    account = Sebas::Platform::Setup::ChannelAccount.new("wecom", "corp",
      {"mode" => "aibot-longconn"})
      .with_credential("corpid", "c1")
      .with_credential("aibot_secret", "bot-secret")
      .with_credential("token", "t1")
    account.credential_refs.keys.sort!.should eq(%w[aibot_secret corpid token])
  end
end
