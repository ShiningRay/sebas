# spec-external-ok: setup/CLI 入口同形与回执脱敏断言，全部零网络
# （M10.2-WP8 #882；真实入口走查留 M10.2-WP9）。
require "spec"
require "json"
require "file_utils"
require "../../../src/platform/setup/answers"
require "../../../src/platform/setup/document"
require "../../../src/platform/onboarding/accounts_qr"
require "../../../src/platform/onboarding/probe"
require "../../../src/channels/telegram/bot_api"

class EntryPointsQqFakeTransport < Sebas::Platform::Onboarding::Qqbot::Transport
  getter urls = [] of String

  def post_json(url : String, body : Hash(String, JSON::Any),
                timeout_s : Int32) : Sebas::Platform::Onboarding::Qqbot::HttpResult
    @urls << url
    Sebas::Platform::Onboarding::Qqbot::HttpResult.new(200, %({"retcode":1,"msg":"denied","data":{}}))
  end
end

describe Sebas::Platform::Setup do
  describe "TelegramManagerAnswers（manager bot 一次性配置）" do
    it "answers.json 只带 owner_user_id：token 以 Secret 包装且不进序列化" do
      token = Sebas::Platform::Setup::Secret.new("manager-token-value")
      manager = Sebas::Platform::Setup::TelegramManagerAnswers.new(123456789_i64, token)
      answers = Sebas::Platform::Setup::Answers.new(provider_id: "deepseek", model: "deepseek-chat",
        telegram_manager: manager)
      raw = answers.to_json
      raw.should contain("telegram_manager")
      raw.should contain("123456789")
      raw.should_not contain("manager-token-value")
      roundtrip = Sebas::Platform::Setup::Answers.parse(raw)
      manager = roundtrip.telegram_manager
      manager.should_not be_nil
      manager.try(&.owner_user_id).should eq(123456789_i64)
      manager.try(&.restored).should be_true # 回放路径占位 token 不得再写 vault
    end

    it "parse 校验 owner_user_id 必须为正整数" do
      base = <<-JSON
        {"schema": 1, "provider": {"id": "deepseek"}, "model": "deepseek-chat",
          "telegram_manager": {"owner_user_id": -1}}
        JSON
      expect_raises(Sebas::Platform::Setup::AnswerError, /positive integer/) do
        Sebas::Platform::Setup::Answers.parse(base)
      end
    end
  end

  describe "document merge（manager_bot 段）" do
    it "生成 channels.telegram.manager_bot（token_ref 指针 + owner）" do
      dir = File.join(Dir.tempdir, "sebas-entry-#{Random::Secure.hex(6)}")
      Dir.mkdir_p(dir)
      config_path = File.join(dir, "config.yaml")
      File.write(config_path, "gateway:\n  data_dir: data\n")
      token = Sebas::Platform::Setup::Secret.new("manager-token-value")
      manager = Sebas::Platform::Setup::TelegramManagerAnswers.new(42_i64, token)
      answers = Sebas::Platform::Setup::Answers.new(provider_id: "deepseek", model: "deepseek-chat",
        telegram_manager: manager)
      document = Sebas::Platform::Setup::Document.new(Path[config_path])
      result = document.merge(answers)
      result.yaml.should contain("manager_bot")
      result.yaml.should contain("keyring:telegram/__manager__/bot_token")
      result.yaml.should contain("owner_user_id: \"42\"")
      result.yaml.should_not contain("manager-token-value")
      FileUtils.rm_rf(dir)
    end
  end

  describe "NetworkProber#probe qqbot（M10.2-WP8 #882）" do
    it "凭据缺失 fail-closed 不发起网络请求" do
      prober = Sebas::Platform::Onboarding::NetworkProber.new
      result = prober.probe("qqbot", nil, {"app_id" => "only-id"})
      result.verified.should be_false
      result.message.should contain("app_id/app_secret 缺失")
    end
  end

  describe "accounts create --qr 入口（Q12=A 与 #1124 QQ 扫码绑定口径）" do
    it "qqbot 走扫码绑定适配器而非旧手工-only 提示（假 Transport 零网络）" do
      output = IO::Memory.new
      dir = Path[Dir.tempdir, "sebas-entry-qr-#{Random::Secure.hex(4)}"]
      Dir.mkdir_p(dir)
      # create_bind_task 回 retcode=1，验证命令确实进入 QQ 扫码 Flow 且失败不落盘
      fake_transport = EntryPointsQqFakeTransport.new
      provider = Sebas::Platform::Onboarding::Qqbot::Provider.new(fake_transport)
      code = Sebas::Platform::Onboarding::AccountsQr.run(["qqbot/ops"], dir, config_path: nil, stdout: output,
        provider_factory: ->(_c : String) { provider.as(Sebas::Platform::Onboarding::Provider?) })
      text = output.to_s
      code.should eq(1)
      fake_transport.urls.should eq(["https://q.qq.com/lite/create_bind_task"])
      text.should contain("扫码")
      text.should_not contain("网页创建，拿到 AppID/AppSecret 后在这里手工配置")
      text.should_not contain("扫码新建")
      FileUtils.rm_rf(dir)
    end

    it "telegram 提示 managed 扫码需要 gateway 运行并保留手工路径" do
      output = IO::Memory.new
      dir = Path[Dir.tempdir, "sebas-entry-qr-tg-#{Random::Secure.hex(4)}"]
      Dir.mkdir_p(dir)
      code = Sebas::Platform::Onboarding::AccountsQr.run(["telegram/ops"], dir, config_path: nil, stdout: output)
      text = output.to_s
      code.should eq(1)
      text.should contain("gateway")
      text.should contain("credential_refs.bot_token")
      FileUtils.rm_rf(dir)
    end
  end
end
