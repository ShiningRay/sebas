require "spec"
require "../../../src/platform/config/loader"

module Sebas
  module Platform
    module Config
      module Wp3WecomHelper
        def self.load(credentials : String) : Config
          Loader.from_content(<<-YAML)
            channels:
              wecom:
                accounts:
                  - id: company-a
                    mode: aibot-longconn
                    credentials: #{credentials}
            agents:
              main: { model: deepseek/chat }
            YAML
        end
      end

      describe "WeCom aibot credential compatibility (M8.7-WP3 #822)" do
        it "accepts a bot_id-only config" do
          config = Wp3WecomHelper.load("{ bot_id: b-1, aibot_secret: s-1 }")
          config.channels.wecom.try(&.accounts.first.credentials["bot_id"]).should eq("b-1")
          config.channels.wecom.try(&.accounts.first.credentials["aibot_secret"]).should eq("s-1")
        end

        it "accepts a legacy corpid-only config unchanged" do
          config = Wp3WecomHelper.load("{ corpid: c-legacy, aibot_secret: s-1 }")
          config.channels.wecom.try(&.accounts.first.credentials["corpid"]).should eq("c-legacy")
        end

        it "accepts credential refs for bot_id" do
          config = Loader.from_content(<<-YAML)
            channels:
              wecom:
                accounts:
                  - id: company-a
                    mode: aibot-longconn
                    credential_refs:
                      bot_id: keyring:wecom/company-a/bot_id
                      aibot_secret: keyring:wecom/company-a/aibot_secret
            agents:
              main: { model: deepseek/chat }
            YAML
          config.channels.wecom.try(&.accounts.first.credential_refs["bot_id"]).should eq("keyring:wecom/company-a/bot_id")
        end

        it "fails when both bot_id and corpid are missing" do
          ex = expect_raises(ValidationError) { Wp3WecomHelper.load("{ aibot_secret: s-1 }") }
          ex.message.to_s.should contain("credentials.bot_id or corpid is required")
        end

        it "fails when aibot_secret is missing even with bot_id" do
          ex = expect_raises(ValidationError) { Wp3WecomHelper.load("{ bot_id: b-1 }") }
          ex.message.to_s.should contain("credentials.aibot_secret is required")
        end

        it "fails when bot_id and corpid are blank strings" do
          ex = expect_raises(ValidationError) { Wp3WecomHelper.load(%({ bot_id: "", corpid: "", aibot_secret: s-1 })) }
          ex.message.to_s.should contain("credentials.bot_id or corpid is required")
        end
      end
    end
  end
end
