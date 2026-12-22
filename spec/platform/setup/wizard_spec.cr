# spec-external-ok: 向导提示与默认值断言，URL 只出现在被解析的配置里
# 行式问答（M4x-Setup-WP2，#558）。
#
# 覆盖契约 `interactive-setup.md` 的状态机与「退/取消/EOF」语义：
# - 合法路径一次走完，`Answers` 与「同语义 answers.json」解析结果一致；
# - 非法值在提问处重问，不进入下一轮；
# - Review 选「重新填写」回到 Provider 步；
# - `:cancel` 与 EOF 都取消，不产生配置；
# - 秘密不回显（走隐藏输入后输出流里不出现明文）。
require "spec"
require "file_utils"
require "../../../src/platform/config/loader"
require "../../../src/platform/setup/ui"
require "../../../src/platform/setup/wizard"
require "../../../src/platform/setup/document"

private def setup_feed(lines : Array(String)) : IO::Memory
  IO::Memory.new(lines.join("\n") + "\n")
end

private def setup_config_path : Path
  ::Path[Dir.tempdir, "setup-wizard-#{Random.rand(1_000_000)}", "config.yaml"]
end

private def setup_dir : Path
  ::Path[Dir.tempdir, "setup-wizard-#{Random.rand(1_000_000)}", "data"]
end

private def setup_run(feed : Array(String), output : IO::Memory) : Sebas::Platform::Setup::Answers
  wizard = Sebas::Platform::Setup::Wizard.new(Sebas::Platform::Setup::Ui.new(setup_feed(feed), output), setup_config_path, setup_dir)
  answers = wizard.run
  raise "expected the wizard to finish" if answers.nil?
  answers
end

# #823：扫码分支只登记 LandingRequest，不直接写配置/vault——
# 落地由外层提交事务之后的 Landing 判定。
class WizardQrProvider < Sebas::Platform::Onboarding::Provider
  getter platform : String = "wecom"
  getter device_code : String = "dev-qr"

  # 假适配器可回传非秘密元数据，用于断言向导把 FlowResult.account_fields
  # 原样放进 LandingRequest；真实 wecom 目前不返回平台元数据。
  def initialize(@account_fields : Hash(String, String) = {} of String => String)
  end

  def platform_metadata : Hash(String, String)
    @account_fields.dup
  end

  def begin_authorization(now : Int64) : Sebas::Platform::Onboarding::BeginResult
    Sebas::Platform::Onboarding::BeginResult.new("https://example.test/wizard-qr", 300, 5, "wecom")
  end

  def poll(state : Sebas::Platform::Onboarding::PollState) : Sebas::Platform::Onboarding::PollOutcome
    Sebas::Platform::Onboarding::PollOutcome.new(Sebas::Platform::Onboarding::PollStatus::Authorized)
  end

  def credentials : Hash(String, String)
    {"bot_id" => "bot-1", "aibot_secret" => "sec_wc"}
  end

  def creator : String?
    "zhangsan"
  end
end

describe Sebas::Platform::Setup::Wizard do
  it "合法输入走完六步并得到可提交的 Answers" do
    output = IO::Memory.new
    answers = setup_run(["1", "2", "", "", "", "", "", "", ""], output)
    answers.provider_id.should eq("deepseek")
    answers.model.should eq("deepseek-chat")
    answers.agent_id.should eq("main")
    answers.channel.should eq("tui")
    answers.peer.should eq("*")
    answers.credential.should be_nil
    # 与同语义 answers.json 解析结果一致（交互与文件两条入口同源）。
    roundtrip = Sebas::Platform::Setup::Answers.parse(answers.to_json)
    roundtrip.provider_id.should eq(answers.provider_id)
    roundtrip.model.should eq(answers.model)
    roundtrip.agent_id.should eq(answers.agent_id)
    roundtrip.channel.should eq(answers.channel)
    roundtrip.peer.should eq(answers.peer)
  end

  it "非法选项与非法标识符都在原处重问" do
    output = IO::Memory.new
    # provider 先给越界数字、agent 先给大写非法名，再给正确值。
    answers = setup_run(["9", "1", "2", "", "BadId", "main", "", "", "", "", "", ""], output)
    answers.agent_id.should eq("main")
    output.to_s.should contain("请输入 1–5")
  end

  it "Review 选「重新填写」回到第一步并允许改模型" do
    output = IO::Memory.new
    feed = ["1", "2", "first-model", "", "", "", "", "", "2", "1", "2", "second-model", "", "", "", "", "", "1"]
    answers = setup_run(feed, output)
    answers.model.should eq("second-model")
  end

  it ":cancel 取消返回 nil" do
    output = IO::Memory.new
    ui = Sebas::Platform::Setup::Ui.new(setup_feed([":cancel"]), output)
    Sebas::Platform::Setup::Wizard.new(ui, setup_config_path, setup_dir).run.should be_nil
  end

  it "EOF 取消返回 nil" do
    output = IO::Memory.new
    ui = Sebas::Platform::Setup::Ui.new(IO::Memory.new(""), output)
    Sebas::Platform::Setup::Wizard.new(ui, setup_config_path, setup_dir).run.should be_nil
  end

  it "已有配置时给脱敏摘要，选「退出」不产生答案" do
    existing = Sebas::Platform::Config::Loader.from_content(<<-YAML)
      providers:
        deepseek:
          api_key: sk-live-should-not-print
          protocol: openai-compatible
          base_url: https://api.deepseek.com
      agents:
        main:
          provider: deepseek
          model: deepseek-chat
      YAML
    output = IO::Memory.new
    ui = Sebas::Platform::Setup::Ui.new(setup_feed(["3"]), output)
    wizard = Sebas::Platform::Setup::Wizard.new(ui, setup_config_path, setup_dir, existing: existing)
    wizard.run.should be_nil
    text = output.to_s
    text.should contain("发现现有配置")
    text.should contain("Providers  deepseek")
    text.should contain("Agents     main(deepseek-chat)")
    text.should_not contain("sk-live-should-not-print")
  end

  it "已有配置时「复用并补充」沿用旧值作为默认" do
    existing = Sebas::Platform::Config::Loader.from_content(<<-YAML)
      providers:
        deepseek:
          api_key: sk-live-should-not-print
          protocol: openai-compatible
      agents:
        main:
          provider: deepseek
          model: deepseek-chat
      YAML
    output = IO::Memory.new
    feed = ["1", "1", "2", "", "", "", "", "", "", ""]
    ui = Sebas::Platform::Setup::Ui.new(setup_feed(feed), output)
    wizard = Sebas::Platform::Setup::Wizard.new(ui, setup_config_path, setup_dir, existing: existing)
    answers = wizard.run
    raise "expected the wizard to finish" if answers.nil?
    answers.provider_id.should eq("deepseek")
    answers.model.should eq("deepseek-chat")
  end

  it "秘密不回显" do
    output = IO::Memory.new
    answers = setup_run(["1", "1", "sk-secret-value", "", "", "", "", "", "", ""], output)
    answers.credential.should_not be_nil
    output.to_s.should_not contain("sk-secret-value")
  end

  # #818：aibot 形态只问 mode + corpid/aibot_secret，不再问 callback_path，
  # 且问答流产出的账号直接可被 Loader 接受。
  it "wecom aibot 形态只问必需项，产出可过 Loader" do
    output = IO::Memory.new
    feed = [
      "1", "1", "sk-secret-value", # provider / 新 key / 秘密
      "", "",                      # model / agent id
      "",                          # 显示名
      "",                          # 首个渠道 tui
      "3",                         # 添加 wecom 账号（选项 = 不再添加 + email/wecom/lark/slack）
      "1",                         # 创建方式：手工填写凭据
      "corp-bot",                  # 账号 id
      "aibot-longconn",            # mode
      "c1", "bot-secret",          # corpid / aibot_secret
      "1",                         # 不再添加
      "",                          # peer 默认 *
      "1",                         # 确认保存
    ]
    answers = setup_run(feed, output)
    account = answers.channels.first
    account.channel.should eq("wecom")
    account.fields["mode"].should eq("aibot-longconn")
    account.fields.has_key?("callback_path").should be_false
    account.credential_refs.keys.sort!.should eq(%w[aibot_secret corpid])

    dir = File.join(Dir.tempdir, "sebas-wizard-aibot-#{Random::Secure.hex(6)}")
    Dir.mkdir_p(dir)
    begin
      yaml = Sebas::Platform::Setup::Document.new(Path[dir], "").merge(answers).yaml
      yaml.should_not contain("bot-secret")
      path = Path[dir, "config.yaml"]
      File.write(path, yaml)
      Dir.mkdir_p(File.join(dir, "agents", "main"))
      File.write(File.join(dir, "agents", "main", "SOUL.md"), "test persona\n")
      config = Sebas::Platform::Config::Loader.load(path, Path[dir])
      config.channels.wecom.try(&.accounts.first.mode).should eq("aibot-longconn")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "扫码分支只登记 LandingRequest，不直接写配置或 vault" do
    output = IO::Memory.new
    feed = [
      "1", "1", "sk-secret-value", # provider / 新 key / 秘密
      "", "",                      # model / agent id
      "",                          # 显示名
      "",                          # 首个渠道 tui
      "3",                         # 添加 wecom 账号
      "2",                         # 创建方式：扫码创建
      "",                          # 账号 id 默认 wecom
      "1",                         # 不再添加
      "",                          # peer 默认 *
      "1",                         # 确认保存
    ]
    config_path = setup_config_path
    dir = setup_dir
    wizard = Sebas::Platform::Setup::Wizard.new(
      Sebas::Platform::Setup::Ui.new(setup_feed(feed), output), config_path, dir,
      qr_provider_factory: ->(_channel : String) {
        WizardQrProvider.new(account_fields: {"bot_id" => "meta-bot-1"})
          .as(Sebas::Platform::Onboarding::Provider)
      })
    answers = wizard.run
    answers = answers || raise "expected the wizard to finish"
    answers.channels.should be_empty
    wizard.qr_landings.size.should eq(1)
    landing = wizard.qr_landings.first
    landing.channel.should eq("wecom")
    landing.account_id.should eq("wecom")
    landing.credentials["bot_id"].should eq("bot-1")
    landing.creator.should eq("zhangsan")
    landing.agent_id.should eq("main")
    landing.account_fields.should eq({"bot_id" => "meta-bot-1"})
    File.exists?(config_path).should be_false
    File.exists?(dir).should be_false
    output.to_s.should contain("扫码账号待落地")
  end
end
