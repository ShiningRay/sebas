require "spec"
require "file_utils"
require "../../../src/platform/setup/answers"
require "../../../src/platform/setup/document"

private def setup_tmpdir
  dir = File.join(Dir.tempdir, "sebas-channel-accounts-#{Random::Secure.hex(6)}")
  Dir.mkdir_p(dir)
  dir
end

private def setup_answers(channels : Array(Sebas::Platform::Setup::ChannelAccount)) : Sebas::Platform::Setup::Answers
  Sebas::Platform::Setup::Answers.new(provider_id: "deepseek", model: "deepseek-chat", channels: channels)
end

describe Sebas::Platform::Setup::ChannelAccount do
  it "拒绝未知渠道、非法 id 与多余字段" do
    expect_raises(Sebas::Platform::Setup::AnswerError) do
      Sebas::Platform::Setup::ChannelAccount.new("telegram", "ops")
    end
    expect_raises(Sebas::Platform::Setup::AnswerError) do
      Sebas::Platform::Setup::ChannelAccount.new("email", "Ops Team")
    end
    expect_raises(Sebas::Platform::Setup::AnswerError) do
      Sebas::Platform::Setup::ChannelAccount.new("email", "ops", {"platform" => "x", "nope" => "y"})
    end
  end

  it "JSON 里只有非秘密字段，秘密恒脱敏" do
    account = Sebas::Platform::Setup::ChannelAccount.new("email", "ops",
      {"platform" => "imap.example.com"})
    with_secret = account.with_credential("password", "hunter2")
    raw = with_secret.to_json
    raw.should contain("\"channel\":\"email\"")
    raw.should contain("\"platform\"")
    raw.should_not contain("hunter2")
    with_secret.credential_ref("password").should eq("keyring:email/ops/password")
    with_secret.inspect.should contain("REDACTED")
  end
end

describe "Sebas::Platform::Setup::Answers with channel accounts" do
  it "同一渠道下重复 id 被拒" do
    account = Sebas::Platform::Setup::ChannelAccount.new("wecom", "corp")
    expect_raises(Sebas::Platform::Setup::AnswerError) do
      setup_answers([account, account])
    end
  end

  it "JSON 往返保留渠道账号且不含秘密" do
    account = Sebas::Platform::Setup::ChannelAccount.new("lark", "team",
      {"platform" => "feishu.cn", "receive" => "webhook"})
      .with_credential("app_id", "cli_xxx")
      .with_credential("app_secret", "app-secret")
    answers = setup_answers([account])
    raw = answers.to_json
    raw.should_not contain("app-secret")
    parsed = Sebas::Platform::Setup::Answers.parse(raw)
    parsed.channels.size.should eq(1)
    parsed.channels.first.channel.should eq("lark")
    parsed.channels.first.id.should eq("team")
    parsed.channels.first.fields["platform"].should eq("feishu.cn")
    parsed.channels.first.secrets.should be_empty
    parsed.review_lines.join("\n").should contain("keyring:lark/team/app_secret")
  end
end

describe "Sebas::Platform::Setup::Document channel accounts" do
  it "只写凭据引用，明文秘密不出现" do
    dir = setup_tmpdir
    begin
      account = Sebas::Platform::Setup::ChannelAccount.new("email", "ops",
        {"platform" => "imap.example.com"})
        .with_credential("user", "ops@example.com")
        .with_credential("password", "hunter2")
      result = Sebas::Platform::Setup::Document.new(Path[dir], "").merge(setup_answers([account]))
      result.yaml.should contain("channels:")
      result.yaml.should contain("ops")
      result.yaml.should contain("keyring:email/ops/password")
      result.yaml.should_not contain("hunter2")
      result.changes.should contain("channels.email.accounts[id=ops].credential_refs.password")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "既有账号只补字段，不重复追加" do
    dir = setup_tmpdir
    begin
      yaml = "channels:\n  email:\n    accounts:\n      - id: ops\n        platform: imap.old\n"
      account = Sebas::Platform::Setup::ChannelAccount.new("email", "ops", {"platform" => "imap.new"})
      result = Sebas::Platform::Setup::Document.new(Path[dir], yaml).merge(setup_answers([account]))
      result.yaml.should contain("imap.new")
      result.yaml.should_not contain("imap.old")
      result.yaml.scan("id: ops").size.should eq(1)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
end
