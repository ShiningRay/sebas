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

# `sebas setup` 写出的 YAML 必须自己过 Loader——否则向导会产出一份
# 「保存成功但起不来」的配置，这是 #560 要堵的那类失败。
describe "Setup 渠道账号与 Loader 联调口径" do
  it "生成的 email 账号凭引用通过 Loader 校验" do
    dir = channel_config_dir
    begin
      account = Sebas::Platform::Setup::ChannelAccount.new("email", "ops",
        {"platform" => "imap.example.com"})
        .with_credential("user", "ops@example.com")
        .with_credential("password", "hunter2")
      answers = Sebas::Platform::Setup::Answers.new(
        provider_id: "deepseek", model: "deepseek-chat", channels: [account])
      yaml = Sebas::Platform::Setup::Document.new(Path[dir], "").merge(answers).yaml
      yaml.should_not contain("hunter2")
      yaml.should contain("keyring:email/ops/password")
      path = Path[dir, "config.yaml"]
      File.write(path, yaml)
      # persona 由事务另行发布（§3.4）；本用例只验渠道段，故手工补上。
      Dir.mkdir_p(File.join(dir, "agents", "main"))
      File.write(File.join(dir, "agents", "main", "SOUL.md"), "test persona\n")
      config = Sebas::Platform::Config::Loader.load(path, Path[dir])
      config.channels.email.should_not be_nil
      accounts = config.channels.email.try(&.accounts) || [] of Sebas::Platform::Config::EmailAccount
      accounts.map(&.id).should eq(["ops"])
      accounts.first.platform.should eq("imap.example.com")
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
