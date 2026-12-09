require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# #630 复现用例：`agents.<name>.tools.allow` 出现时，gateway 跑完 turn 后
# 进程以异常状态退出（退出码 1，无栈）。第二例让模型真的发起一次工具调用。

class ToolsAllowProvider < ::Sebas::Providers::Provider
  @@script = [] of String
  @@count = 0
  @@seen = [] of Array(::Sebas::Providers::Message)

  def self.script=(script : Array(String))
    @@script = script
    @@count = 0
    @@seen = [] of Array(::Sebas::Providers::Message)
  end

  def self.seen : Array(Array(::Sebas::Providers::Message))
    @@seen
  end

  def initialize(model : String = "fake/chat")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@seen << messages
    index = @@count
    @@count += 1
    ::Sebas::Providers::Completion.new(@@script[index]? || "done", nil)
  end
end

def tools_allow_web_yaml(allow : String?) : String
  yaml = tools_allow_yaml(allow)
  yaml + "\n" + <<-YAML
    web:
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
      fetch:
        enabled: true
    YAML
end

def tools_allow_yaml(allow : String?) : String
  String.build do |io|
    io << gw_random_port_yaml << "\n"
    io << <<-YAML
      channels:
        email:
          accounts:
            - id: test-acc
              platform: 127.0.0.1
              receive: imap-idle
              smtp: { port: 2525, tls: none }
              credentials: { user: me@example.com, password: p }
      agents:
        main:
          model: fake/chat
      YAML
    io << "\n"
    io << "    tools:\n      allow: [\"#{allow}\"]\n" if allow
    io << <<-YAML
      bindings:
        - { channel: email, account: test-acc, peer: "*", agent: main }
      YAML
  end
end

def with_tools_allow_gateway(dir : Path, yaml : String, script : Array(String) = ["ok"], &)
  ToolsAllowProvider.script = script
  path = dir / "config.yml"
  File.write(path, yaml)
  config_path = ENV["REPRO_EMPTY_PATH"]? == "1" ? "" : path.to_s
  gateway = ::Sebas::Platform::CLI::Gateway.new(
    ::Sebas::Platform::Config::Loader.load(path), dir, config_path
  ) { |_agent, _key| ToolsAllowProvider.new }
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
  gateway.run
  begin
    yield gateway
  ensure
    gateway.shutdown
    smtp.close
  end
end

def tools_allow_turn(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String) : Bool
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", "allow@example.com", "hello"
  ))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }
end

def gateway_prompt(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String) : String
  tools_allow_turn(gateway, event_id).should be_true
  ToolsAllowProvider.seen.last.first.content
end

describe "#630 tools.allow 存在时的退出" do
  it "parses the allowlist and exits cleanly" do
    dir = gateway_tmp_dir("tools-allow-parse")
    with_tools_allow_gateway(dir, tools_allow_yaml("*")) do |gateway|
      gateway.config.agents["main"].tools.try(&.allow).should eq(["*"])
      tools_allow_turn(gateway, "evt-allow-parse").should be_true
    end
  end

  it "keeps web tools off the face when the allowlist excludes them (#484 期望)" do
    dir = gateway_tmp_dir("tools-allow-web")
    with_tools_allow_gateway(dir, tools_allow_web_yaml("memory.search"), ["never used"]) do |gateway|
      prompt = gateway_prompt(gateway, "evt-allow-web")
      prompt.should contain("memory.search")
      prompt.should_not contain("web.search")
      prompt.should_not contain("web.fetch")
    end
  end

  it "runs a tool call end to end and exits cleanly" do
    dir = gateway_tmp_dir("tools-allow-call")
    script = [
      %(```json\n{"tool": "memory.search", "args": {"query": "hello"}}\n```),
      "done",
    ]
    with_tools_allow_gateway(dir, tools_allow_yaml("*"), script) do |gateway|
      tools_allow_turn(gateway, "evt-allow-call").should be_true
    end
  end
end
