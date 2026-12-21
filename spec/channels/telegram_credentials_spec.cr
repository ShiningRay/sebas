# spec-external-ok: Telegram 凭据三形态与 manager 探测断言，全部零网络（M10.2-WP6 #880）。
require "spec"
require "json"
require "../../src/platform/config/loader"
require "../../src/channels/telegram/bot_api"
require "../../src/channels/telegram/manager_probe"

private VALID_YAML = <<-YAML
  channels:
    email:
      accounts:
        - id: personal-mailbox
          platform: imap.example.com
          receive: imap-idle
          smtp: { host: smtp.example.com, port: 465, tls: implicit }
          credentials:
            user: someone@example.com
            password: secret
  agents:
    main:
      model: deepseek/chat
      api_key: sk-test
      memory: { window: 50 }
      tools: { allow: ["*"] }
  bindings:
    - { channel: email, account: personal-mailbox, peer: "*", agent: main }
  gateway:
    http: { bind: 127.0.0.1, port: 18790, auth: token }
    ipc: { mode: auto, port: 18791 }
    data_dir: data
  YAML

# telegram 段并入既有 channels: 键（避免顶层键重复覆盖 email 账号）。
private def tg_yaml(fields : String) : String
  VALID_YAML.sub("channels:\n", "channels:\n  telegram:\n    accounts:\n      - id: main\n" + fields)
end

module Sebas
  module Platform
    module Config
      # M10.2-WP6 #880（契约 §3）：bot_token 三形态可加载与 dual-read 优先级。
      describe Loader do
        it "loads bot_token in credentials plaintext form" do
          config = Loader.from_content(tg_yaml(%(        credentials:\n          bot_token: "123456:PLAIN"\n)))
          account = config.channels.telegram.try(&.accounts.first)
          account.should_not be_nil
          account.try(&.credentials["bot_token"]?).should eq("123456:PLAIN")
          account.try(&.effective_bot_token).should eq("123456:PLAIN")
        end

        it "loads bot_token in credential_refs form" do
          config = Loader.from_content(tg_yaml("        bot_username: sebas_main_bot\n        credential_refs:\n          bot_token: \"keyring:telegram/main/bot_token\"\n"))
          account = config.channels.telegram.try(&.accounts.first)
          account.should_not be_nil
          account.try(&.credential_refs["bot_token"]?).should eq("keyring:telegram/main/bot_token")
          account.try(&.bot_username).should eq("sebas_main_bot")
          # refs 未解析前（Loader 层）无旧直接字段可回退 → effective 为空
          account.try(&.effective_bot_token).should be_nil
          account.try(&.credentials_complete?).should be_true
        end

        it "legacy bot_token-only config loads unchanged (旧配置零改动)" do
          config = Loader.from_content(tg_yaml("        bot_token: \"123456:LEGACY\"\n"))
          account = config.channels.telegram.try(&.accounts.first)
          account.should_not be_nil
          account.try(&.effective_bot_token).should eq("123456:LEGACY")
          account.try(&.credentials_complete?).should be_true
        end

        it "dual-read priority: credentials (resolved refs) beat legacy direct field" do
          config = Loader.from_content(tg_yaml("        bot_token: \"123456:LEGACY\"\n        credentials:\n          bot_token: \"123456:RESOLVED\"\n"))
          account = config.channels.telegram.try(&.accounts.first)
          account.should_not be_nil
          account.try(&.effective_bot_token).should eq("123456:RESOLVED")
        end
      end
    end
  end
end

module Sebas
  module Channels
    module Telegram
      # M10.2-WP6 #880（契约 §6.5）：manager token 探测——can_manage_bots 分流。
      describe ManagerProbe do
        it "accepts a manager token with can_manage_bots=true" do
          api = ProbeFakeApi.new(%({"result": {"id": 1, "can_manage_bots": true}}))
          verdict = ManagerProbe.verify(api)
          verdict.ok?.should be_true
          verdict.error.should be_nil
        end

        it "rejects a valid token without can_manage_bots" do
          api = ProbeFakeApi.new(%({"result": {"id": 1, "can_manage_bots": false}}))
          verdict = ManagerProbe.verify(api)
          verdict.ok?.should be_false
          verdict.error.try(&.includes?("can_manage_bots")).should be_true
        end

        it "fails closed on getMe error (token invalid / network)" do
          api = ProbeErrorApi.new
          verdict = ManagerProbe.verify(api)
          verdict.ok?.should be_false
          verdict.error.should_not be_nil
        end
      end

      class ProbeFakeApi < BotApi
        @body : String

        def initialize(@body : String)
          super("probe-token", nil)
        end

        def me : ::JSON::Any?
          ::JSON.parse(@body)
        end
      end

      class ProbeErrorApi < BotApi
        def initialize
          super("probe-token", nil)
        end

        def me : ::JSON::Any?
          raise BotApiError.new("Unauthorized", 401)
        end
      end
    end
  end
end
