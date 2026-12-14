require "spec"
require "../../../src/sebas"
require "../../../src/platform/cli/gateway_hooks"

module Sebas
  describe "hook session key derivation (M9.6-WP3 #738)" do
    it "keeps the main owner when the workflow has no agent" do
      ::Sebas::Platform::CLI::GatewayHooks.hook_session_key("deploy")
        .should eq("agent:main:hooks:webhook:deploy")
    end

    it "derives the workflow agent as the owner segment" do
      ::Sebas::Platform::CLI::GatewayHooks.hook_session_key("deploy", "scribe")
        .should eq("agent:scribe:hooks:webhook:deploy")
    end

    it "keeps the five-segment shape and treats blank agent as main" do
      key = ::Sebas::Platform::CLI::GatewayHooks.hook_session_key("deploy", "scribe")
      key.split(":").size.should eq(5)
      ::Sebas::Platform::CLI::GatewayHooks.hook_session_key("deploy", "")
        .should eq("agent:main:hooks:webhook:deploy")
    end
  end
end
