require "spec"
require "../../src/routing/binding"
require "../../src/platform/cli/tui_bindings"

private def solo_route_config(yaml : String) : Sebas::Platform::Config::Config
  Sebas::Platform::Config::Loader.from_content(yaml)
end

module Sebas
  describe "solo inbound routing and TUI resolution" do
    it "non-solo routing keeps binding most-specific, group and owner-only guards" do
      config = solo_route_config(<<-YAML)
        agents:
          main: { model: fake/chat }
          helper: { model: fake/h }
        bindings:
          - { channel: email, peer: "*", agent: helper }
        YAML
      rules = config.bindings.map { |b| Routing::BindingRule.new(b.channel, b.account || "*", b.peer || "*", b.agent) }
      Routing::Table.resolve(config, rules, "email", "acc", "a@b", "p2p").should eq("helper")
      Routing::Table.resolve(config, rules, "telegram", "acc", "-100", "group").should be_nil
      Routing::Table.resolve(config, rules, "weixin", "acc", "stranger", "p2p").should be_nil
      Routing::Table.resolve(config, rules, "qqbot", "acc", "c2c:stranger", "p2p").should be_nil
    end

    it "solo routing locks every channel/account/conversation shape to the sole agent" do
      config = solo_route_config(<<-YAML)
        mode: solo
        agents:
          assistant: { model: fake/chat }
        YAML
      rules = [Routing::BindingRule.new("*", "*", "*", "ghost")]

      Routing::Table.resolve(config, rules, "email", "acc-a", "alice@example.com", "p2p").should eq("assistant")
      Routing::Table.resolve(config, rules, "email", "acc-b", "bob@example.com", "p2p").should eq("assistant")
      Routing::Table.resolve(config, rules, "lark", "lark-a", "oc_room", "group").should eq("assistant")
      Routing::Table.resolve(config, rules, "telegram", "tg-a", "-100123", "group").should eq("assistant")
      Routing::Table.resolve(config, rules, "weixin", "wx-a", "wx_stranger", "p2p").should eq("assistant")
      Routing::Table.resolve(config, rules, "qqbot", "qq-a", "c2c_openid", "p2p").should eq("assistant")
    end

    it "unvalidated multi-agent solo configs fail closed instead of picking an arbitrary agent" do
      invalid = Platform::Config::Config.from_yaml(<<-YAML)
        mode: solo
        agents:
          a: { model: fake/a }
          b: { model: fake/b }
        YAML
      invalid.solo_agent_id.should be_nil
      invalid.default_agent_id.should eq("main")
      Routing::Table.resolve(invalid, [] of Routing::BindingRule, "email", "acc", "p", "p2p").should be_nil
    end

    it "TUI resolves and accepts only the solo agent without requiring a tui binding" do
      config = solo_route_config(<<-YAML)
        mode: solo
        agents:
          assistant: { model: fake/chat }
        YAML
      Platform::CLI::TuiBindings.resolve(config).should eq("assistant")
      Platform::CLI::TuiBindings.accepts?(config, "operator", "assistant").should be_true
      Platform::CLI::TuiBindings.accepts?(config, "operator", "main").should be_false
      Platform::CLI::TuiBindings.session_keys(config, "operator").should eq(["agent:assistant:local:tui:operator"])
    end
  end
end
