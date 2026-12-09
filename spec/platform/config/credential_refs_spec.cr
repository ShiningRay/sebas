require "spec"
require "../../../src/platform/config/loader"

# 渠道凭据引用的配置面（M4x-Setup-WP4 #560）：loader 接受引用、且拒绝指错
# 渠道/账号的引用；引用可以顶替明文满足必填项。
# heredoc 会被去缩进，直接拼在 channels: 之后会造出非法 YAML；统一缩进两格再拼。
private def credential_refs_yaml(channel_block : String) : String
  body = channel_block.lines.map { |line| "  #{line}" }.join("\n")
  "agents:\n  main: { model: fake/chat }\nchannels:\n#{body}\n"
end

private def credential_refs_config(channel_block : String) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(credential_refs_yaml(channel_block))
end

private def credential_refs_errors(channel_block : String) : Array(String)
  ::Sebas::Platform::Config::Loader.from_content(credential_refs_yaml(channel_block))
  [] of String
rescue ex : ::Sebas::Platform::Config::ConfigError
  ex.message.to_s.lines.map(&.strip).reject(&.empty?)
end

describe "渠道凭据引用（M4x-Setup-WP4 #560）" do
  it "email：只给引用即可通过必填校验" do
    config = credential_refs_config(<<-YAML)
      email:
        accounts:
          - id: main
            platform: imap.example.com
            receive: imap-idle
            credential_refs:
              user: keyring:email/main/user
              password: keyring:email/main/password
      YAML
    account = config.channels.email.try(&.accounts.first)
    account.should_not be_nil
    next unless account
    account.credential_refs["password"].should eq("keyring:email/main/password")
    account.credentials.should be_empty
  end

  it "email：明文与引用都缺时报必填错误" do
    errors = credential_refs_errors(<<-YAML)
      email:
        accounts:
          - id: main
            platform: imap.example.com
            receive: imap-idle
            credential_refs:
              user: keyring:email/main/user
      YAML
    errors.join("\n").should contain("credentials.password is required")
  end

  it "引用指向别的账号时拒绝" do
    errors = credential_refs_errors(<<-YAML)
      email:
        accounts:
          - id: main
            platform: imap.example.com
            receive: imap-idle
            credential_refs:
              user: keyring:email/other/user
              password: keyring:email/other/password
      YAML
    joined = errors.join("\n")
    joined.should contain("credential_refs.user is invalid")
    joined.should contain("指向账号 'other'")
  end

  it "引用指向别的渠道时拒绝" do
    errors = credential_refs_errors(<<-YAML)
      wecom:
        accounts:
          - id: bot
            mode: aibot-longconn
            credential_refs:
              corpid: keyring:lark/bot/corpid
              aibot_secret: keyring:wecom/bot/aibot_secret
      YAML
    errors.join("\n").should contain("指向渠道 'lark'")
  end

  it "wecom aibot：只给引用即可通过校验" do
    config = credential_refs_config(<<-YAML)
      wecom:
        accounts:
          - id: bot
            mode: aibot-longconn
            credential_refs:
              corpid: keyring:wecom/bot/corpid
              aibot_secret: keyring:wecom/bot/aibot_secret
      YAML
    (config.channels.wecom.try(&.accounts.first.credential_refs.size) || 0).should eq(2)
  end

  it "lark webhook：只给引用即可通过校验" do
    config = credential_refs_config(<<-YAML)
      lark:
        accounts:
          - id: bot
            platform: feishu.cn
            receive: webhook
            credential_refs:
              app_id: keyring:lark/bot/app_id
              app_secret: keyring:lark/bot/app_secret
      YAML
    (config.channels.lark.try(&.accounts.first.credential_refs.size) || 0).should eq(2)
  end

  it "非 keyring: 前缀的引用被拒" do
    errors = credential_refs_errors(<<-YAML)
      email:
        accounts:
          - id: main
            platform: imap.example.com
            receive: imap-idle
            credential_refs:
              user: plain-user
              password: plain-password
      YAML
    errors.join("\n").should contain("必须以 keyring: 开头")
  end
end
