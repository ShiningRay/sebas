# spec-external-ok: api_base_url 只是 weixin 账号配置的字符串样本，装配测试用内存桩、不发起任何网络请求
require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"

# 企微/飞书生产装配（M4x-Setup-前置B #561）：配置进真 gateway 后账号被绑定，
# runtime 不支持的形态显式拒绝（不静默跳过），热更新增删改按口径生效。
WECOM_AES_KEY = "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq"

def messenger_yaml(wecom : String?, lark : String?, weixin : String? = nil) : String
  sections = [] of String
  sections << "  wecom:\n    accounts:\n#{wecom}" if wecom
  sections << "  lark:\n    accounts:\n#{lark}" if lark
  sections << "  weixin:\n    accounts:\n#{weixin}" if weixin
  yaml = gw_random_port_yaml + "\n"
  yaml += "channels:\n#{sections.join("\n")}\n" unless sections.empty?
  yaml + <<-YAML
    agents:
      main: { model: fake/chat }
    YAML
end

def messenger_config(wecom : String?, lark : String?, weixin : String? = nil) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(messenger_yaml(wecom, lark, weixin))
end

def wecom_callback_account(id : String = "corp-aaa", token : String = "tok") : String
  <<-YAML
          - id: #{id}
            mode: app-callback
            callback_path: /msg
            credentials: { corpid: #{id}, agentid: ag-1, token: #{token}, aes_key: #{WECOM_AES_KEY}, secret: #{token}-secret }
    YAML
end

def wecom_longconn_account(id : String = "corp-bot") : String
  <<-YAML
          - id: #{id}
            mode: aibot-longconn
            credentials: { corpid: #{id}, aibot_secret: s3cret }
    YAML
end

def lark_webhook_account(id : String = "feishu-main") : String
  <<-YAML
          - id: #{id}
            platform: feishu.cn
            receive: webhook
            credentials: { app_id: cli_a1, app_secret: s1 }
    YAML
end

def lark_ws_account(id : String = "feishu-ws") : String
  <<-YAML
          - id: #{id}
            platform: feishu.cn
            receive: ws-longconn
            credentials: { app_id: cli_a2, app_secret: s2 }
    YAML
end

def email_plain_account(id : String = "mail-main") : String
  <<-YAML
          - id: #{id}
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: u@example.com, password: p }
    YAML
end

def slack_account(id : String = "team-a") : String
  <<-YAML
          - id: #{id}
            credentials: { app_token: xapp-1, bot_token: xoxb-1 }
    YAML
end

def weixin_account(id : String = "wx-main", bot_id : String = "wxbot@im.bot",
                   enabled : Bool = true) : String
  <<-YAML
          - id: #{id}
            bot_type: 3
            bot_id: #{bot_id}
            api_base_url: https://ilinkai.weixin.qq.com
            enabled: #{enabled}
            credential_refs:
              bot_token: "keyring:weixin/#{id}/bot_token"
    YAML
end

def qqbot_account(id : String = "bot-1", app_id : String = "app-one") : String
  <<-YAML
          - id: #{id}
            app_id: "#{app_id}"
            api_base_url: https://api.bot.qq.com
            credential_refs:
              app_id: "keyring:qqbot/#{id}/app_id"
              app_secret: "keyring:qqbot/#{id}/app_secret"
    YAML
end

def qqbot_messenger_yaml(app_id : String = "app-one", id : String = "bot-1") : String
  yaml = gw_random_port_yaml + "\n"
  yaml += "channels:\n  qqbot:\n    accounts:\n#{qqbot_account(id, app_id)}\n"
  yaml += <<-YAML
    agents:
      main: { model: fake/chat }
    YAML
  yaml
end

def qqbot_messenger_config(app_id : String = "app-one", id : String = "bot-1") : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(qqbot_messenger_yaml(app_id, id))
end

# 热重载 spy：不真起 QQ 网络适配器，只验证 reload 是否摘旧建新。
class QqbotReloadSpyGateway < ::Sebas::Platform::CLI::Gateway
  getter qqbot_register_calls = [] of {String, Bool}
  getter qqbot_detach_calls = [] of String

  private def register_qqbot_adapter(account : ::Sebas::Platform::Config::QqbotAccount,
                                     start : Bool = false) : Nil
    @qqbot_register_calls << {account.app_id, start}
  end

  private def detach_channel_account(channel_type : String, account_id : String) : Nil
    @qqbot_detach_calls << "#{channel_type}/#{account_id}" if channel_type == "qqbot"
    super
  end
end

def messenger_slack_config(account : String) : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n"
  yaml += "channels:\n  slack:\n    accounts:\n#{account}\n"
  yaml += <<-YAML
    agents:
      main: { model: fake/chat }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

module Sebas
  describe "gateway messenger channel wiring (M4x-Setup-前置B #561)" do
    it "把 app-callback 形态的企微账号绑进渠道注册表（可在 /cb 回调面路由）" do
      dir = gateway_tmp_dir("messenger-wecom")
      gateway = Platform::CLI::Gateway.new(messenger_config(wecom_callback_account, nil), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("wecom", "corp-aaa").should be_a(Channels::Wecom::WecomCallbackAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "把 webhook 形态的飞书账号绑进渠道注册表" do
      dir = gateway_tmp_dir("messenger-lark")
      gateway = Platform::CLI::Gateway.new(messenger_config(nil, lark_webhook_account), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("lark", "feishu-main").should be_a(Channels::Lark::LarkCallbackAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "把 AIBot 长连接形态的企微账号绑进渠道注册表（M8.1-WP3 #233）" do
      dir = gateway_tmp_dir("messenger-wecom-longconn")
      gateway = Platform::CLI::Gateway.new(messenger_config(wecom_longconn_account, nil), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("wecom", "corp-bot").should be_a(Channels::Wecom::AibotLongconnAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "把 ws-longconn 形态的飞书账号绑进渠道注册表（M8.1-WP4 #234）" do
      dir = gateway_tmp_dir("messenger-lark-ws")
      gateway = Platform::CLI::Gateway.new(messenger_config(nil, lark_ws_account), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("lark", "feishu-ws").should be_a(Channels::Lark::LarkWsAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "把 Slack Socket Mode 账号绑进渠道注册表（M8.1-WP5 #141）" do
      dir = gateway_tmp_dir("messenger-slack")
      gateway = Platform::CLI::Gateway.new(messenger_slack_config(slack_account), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("slack", "team-a").should be_a(Channels::Slack::SlackChannelAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "把微信 iLink 账号绑进渠道注册表（M10.2-WP4 #878）" do
      dir = gateway_tmp_dir("messenger-weixin")
      gateway = Platform::CLI::Gateway.new(messenger_config(nil, nil, weixin_account), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("weixin", "wx-main").should be_a(Channels::Weixin::RuntimeAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "热更新删除或停用微信账号后适配器摘除（不启动轮询）" do
      two = weixin_account("wx-remove", "wx-remove@im.bot") + "\n" + weixin_account("wx-disable", "wx-disable@im.bot")
      dir = gateway_tmp_dir("messenger-hot-weixin")
      config_path = dir / "config.yaml"
      File.write(config_path, messenger_yaml(nil, nil, two))
      gateway = Platform::CLI::Gateway.new(messenger_config(nil, nil, two), dir, config_path.to_s) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("weixin", "wx-remove").should be_a(Channels::Weixin::RuntimeAdapter)
      gateway.channels.find("weixin", "wx-disable").should be_a(Channels::Weixin::RuntimeAdapter)

      File.write(config_path, messenger_yaml(nil, nil, weixin_account("wx-disable", "wx-disable@im.bot", enabled: false)))
      gateway.trigger_reload
      gateway.channels.find("weixin", "wx-remove").should be_nil
      gateway.channels.find("weixin", "wx-disable").should be_nil
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "支持的账号照常绑定，同批各形态按渠道装配（逐账号隔离）" do
      # Crystal heredoc 不含结尾换行，多条账号必须显式补 "\n"
      accounts = wecom_callback_account("corp-aaa") + "\n" + wecom_longconn_account("corp-bot")
      dir = gateway_tmp_dir("messenger-mixed")
      gateway = Platform::CLI::Gateway.new(messenger_config(accounts, lark_webhook_account), dir) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("wecom", "corp-aaa").should be_a(Channels::Wecom::WecomCallbackAdapter)
      gateway.channels.find("wecom", "corp-bot").should be_a(Channels::Wecom::AibotLongconnAdapter)
      gateway.channels.find("lark", "feishu-main").should_not be_nil
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "热更新改装形态后重建适配器，拒绝标记消失" do
      dir = gateway_tmp_dir("messenger-hot-form")
      config_path = dir / "config.yaml"
      File.write(config_path, messenger_yaml(wecom_longconn_account, nil))
      gateway = Platform::CLI::Gateway.new(messenger_config(wecom_longconn_account, nil), dir, config_path.to_s) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("wecom", "corp-bot").should be_a(Channels::Wecom::AibotLongconnAdapter)

      File.write(config_path, messenger_yaml(wecom_callback_account("corp-bot"), nil))
      gateway.trigger_reload
      gateway.channels.find("wecom", "corp-bot").should be_a(Channels::Wecom::WecomCallbackAdapter)
      gateway.unsupported_channel_forms.should be_empty
      gateway.shutdown
    end

    it "热更新改凭据重建适配器（旧凭据不留任）" do
      dir = gateway_tmp_dir("messenger-hot-cred")
      config_path = dir / "config.yaml"
      File.write(config_path, messenger_yaml(wecom_callback_account, nil))
      gateway = Platform::CLI::Gateway.new(messenger_config(wecom_callback_account, nil), dir, config_path.to_s) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      before = gateway.channels.find("wecom", "corp-aaa")
      before.should_not be_nil

      File.write(config_path, messenger_yaml(wecom_callback_account("corp-aaa", "tok-rotated"), nil))
      gateway.trigger_reload
      after = gateway.channels.find("wecom", "corp-aaa")
      after.should_not be_nil
      after.should_not be(before)
      gateway.shutdown
    end

    it "热更新删除账号后适配器从注册表摘除" do
      dir = gateway_tmp_dir("messenger-hot-remove")
      config_path = dir / "config.yaml"
      File.write(config_path, messenger_yaml(wecom_callback_account, lark_webhook_account))
      gateway = Platform::CLI::Gateway.new(messenger_config(wecom_callback_account, lark_webhook_account), dir, config_path.to_s) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("lark", "feishu-main").should_not be_nil

      File.write(config_path, messenger_yaml(wecom_callback_account, nil))
      gateway.trigger_reload
      gateway.channels.find("lark", "feishu-main").should be_nil
      gateway.channels.find("wecom", "corp-aaa").should_not be_nil
      gateway.shutdown
    end

    it "热更新覆盖 QQ 账号：先摘旧再注册新 app_id，并应用重载" do
      dir = gateway_tmp_dir("messenger-hot-qqbot")
      config_path = dir / "config.yaml"
      File.write(config_path, qqbot_messenger_yaml("app-one"))
      gateway = QqbotReloadSpyGateway.new(qqbot_messenger_config("app-one"), dir, config_path.to_s) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.qqbot_register_calls.should eq([{"app-one", false}])

      File.write(config_path, qqbot_messenger_yaml("app-two"))
      gateway.trigger_reload
      gateway.qqbot_detach_calls.should eq(["qqbot/bot-1"])
      gateway.qqbot_register_calls.should eq([{"app-one", false}, {"app-two", true}])
      gateway.shutdown
    end

    it "热更新删除同名跨渠道账号只摘目标渠道，监督体不误删他渠道（M8 #844）" do
      # email 与 lark 各一个 id: main——运行态复合键回归（热更新删除路径）
      samename_yaml = gw_random_port_yaml + "\n" + <<-YAML
        channels:
          email:
            accounts:
        #{email_plain_account("main")}
          lark:
            accounts:
        #{lark_webhook_account("main")}
        agents:
          main: { model: fake/chat }
        YAML
      dir = gateway_tmp_dir("messenger-hot-samename")
      config_path = dir / "config.yaml"
      File.write(config_path, samename_yaml)
      gateway = Platform::CLI::Gateway.new(
        ::Sebas::Platform::Config::Loader.from_content(samename_yaml), dir, config_path.to_s
      ) do |_agent, _key|
        Providers::FakeProvider.new("fake", ["ok"])
      end
      gateway.channels.find("email", "main").should_not be_nil
      gateway.channels.find("lark", "main").should_not be_nil
      gateway.supervisor.health_status("email", "main").should_not be_nil
      gateway.supervisor.health_status("lark", "main").should_not be_nil

      email_only_yaml = gw_random_port_yaml + "\n" + <<-YAML
        channels:
          email:
            accounts:
        #{email_plain_account("main")}
        agents:
          main: { model: fake/chat }
        YAML
      File.write(config_path, email_only_yaml)
      gateway.trigger_reload
      gateway.channels.find("lark", "main").should be_nil
      gateway.channels.find("email", "main").should_not be_nil
      gateway.supervisor.health_status("lark", "main").should be_nil
      gateway.supervisor.health_status("email", "main").should_not be_nil
      gateway.shutdown
    end
  end
end
