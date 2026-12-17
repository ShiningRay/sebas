require "spec"
require "yaml"
require "../../../src/platform/config/schema"
require "../../../src/platform/config/loader"

# 账号凭据组判定单源（M8.8-WP1 #846）：required_credential_groups 与
# credentials_complete?（gateway 装配 skip / enable 校验 / loader 校验共用），
# 以及 Q4 的 enabled / allow_missing_credentials 缺省与反序列化。
module Sebas
  describe "AccountBase 凭据组与 Q4 字段 (#846)" do
    it "email：user/password 各一组；缺一即不齐" do
      account = ::Sebas::Platform::Config::EmailAccount.from_yaml("---\nid: a\nplatform: h\ncredentials:\n  user: u\n")
      account.credentials_complete?.should be_false
      full = ::Sebas::Platform::Config::EmailAccount.from_yaml("---\nid: a\nplatform: h\ncredentials:\n  user: u\n  password: p\n")
      full.credentials_complete?.should be_true
    end

    it "email：credential_refs 与明文同效" do
      account = ::Sebas::Platform::Config::EmailAccount.from_yaml("---\nid: a\nplatform: h\ncredential_refs:\n  user: keyring:email/a/user\n  password: keyring:email/a/password\n")
      account.credentials_complete?.should be_true
    end

    it "wecom aibot：bot_id 或 corpid 二选一 + aibot_secret 必有" do
      with_corpid = ::Sebas::Platform::Config::WecomAccount.from_yaml("---\nid: a\ncredentials:\n  corpid: c\n  aibot_secret: s\n")
      with_corpid.credentials_complete?.should be_true
      neither = ::Sebas::Platform::Config::WecomAccount.from_yaml("---\nid: a\ncredentials:\n  aibot_secret: s\n")
      neither.credentials_complete?.should be_false
      app_callback = ::Sebas::Platform::Config::WecomAccount.from_yaml("---\nid: a\nmode: app-callback\ncallback_path: /cb\ncredentials:\n  corpid: c\n  agentid: g\n  token: t\n  aes_key: k\n  secret: s\n")
      app_callback.credentials_complete?.should be_true
      app_callback.required_credential_groups.size.should eq(5)
    end

    it "lark/slack：命名凭据齐备性" do
      lark = ::Sebas::Platform::Config::LarkAccount.from_yaml("---\nid: a\nplatform: feishu.cn\ncredentials:\n  app_id: i\n")
      lark.credentials_complete?.should be_false
      slack_full = ::Sebas::Platform::Config::SlackAccount.from_yaml("---\nid: a\ncredentials:\n  app_token: xapp-1\n  bot_token: xoxb-1\n")
      slack_full.credentials_complete?.should be_true
    end

    it "Q4 字段缺省 enabled=true、allow_missing_credentials=false，且可反序列化" do
      account = ::Sebas::Platform::Config::EmailAccount.from_yaml("---\nid: a\nplatform: h\n")
      account.enabled?.should be_true
      account.allow_missing_credentials?.should be_false
      flagged = ::Sebas::Platform::Config::EmailAccount.from_yaml("---\nid: a\nplatform: h\nenabled: false\nallow_missing_credentials: true\n")
      flagged.enabled?.should be_false
      flagged.allow_missing_credentials?.should be_true
    end

    it "loader：allow_missing_credentials 豁免凭据缺失但不豁免结构校验" do
      yaml = <<-YAML
        channels:
          email:
            accounts:
              - id: q4-account
                platform: imap
                receive: imap-idle
                allow_missing_credentials: true
        agents:
          main: { model: fake/chat }
        YAML
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      section = config.channels.email
      raise "channels.email missing" if section.nil?
      account = section.accounts.first
      account.allow_missing_credentials?.should be_true
      account.credentials_complete?.should be_false

      # 结构校验不豁免：缺 platform 仍拒绝
      bad = yaml.gsub("        platform: imap\n", "")
      expect_raises(::Sebas::Platform::Config::ValidationError, "platform") do
        ::Sebas::Platform::Config::Loader.from_content(bad)
      end

      # 普通账号（未置位）继续 fail-closed
      normal = yaml.gsub("        allow_missing_credentials: true\n", "")
      expect_raises(::Sebas::Platform::Config::ValidationError, "credentials.user is required") do
        ::Sebas::Platform::Config::Loader.from_content(normal)
      end
    end
  end
end
