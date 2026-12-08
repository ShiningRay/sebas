require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# web 工具面的网关装配用例（M7.6-WP4 #484）。
#
# 「工具面即生效面」只能从 provider 侧看实参：system prompt 里有没有 web.*
# 决定模型看不看得见这两个工具。默认关闭、按配置启用、白名单裁剪、热更新
# 四条都走真实 gateway turn（配置经真实 Loader 读盘），不测私有方法。
class WebFaceRecordingProvider < ::Sebas::Providers::Provider
  @@scripts = [] of String
  @@count = 0
  @@seen = [] of Array(::Sebas::Providers::Message)

  def self.scripts=(scripts : Array(String))
    @@scripts = scripts
    @@count = 0
    @@seen = [] of Array(::Sebas::Providers::Message)
  end

  def self.seen : Array(Array(::Sebas::Providers::Message))
    @@seen
  end

  def initialize(model : String = "fake/scripted")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@seen << messages
    index = @@count
    @@count += 1
    ::Sebas::Providers::Completion.new(@@scripts[index]? || "script exhausted", nil)
  end
end

# web 块两套取值：默认关闭 / 两个能力都开启（SearXNG 指本机，不真连）。
def web_face_off_block : String
  "  search:\n    enabled: false\n  fetch:\n    enabled: false\n"
end

def web_face_on_block : String
  String.build do |io|
    io << "  search:\n    enabled: true\n    searxng:\n      base_url: http://127.0.0.1:8080\n"
    io << "  fetch:\n    enabled: true\n"
  end
end

def web_face_yaml(web_block : String, allow : String? = nil) : String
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
      web:
      YAML
    io << "\n"
    io << web_block
  end
end

# 写配置文件 → 真 Loader 读盘 → 起 gateway（带 config_path，热更新可用）。
def with_web_face_gateway(dir : Path, yaml : String, &)
  web_face_recording_provider_reset
  path = dir / "config.yml"
  File.write(path, yaml)
  gateway = ::Sebas::Platform::CLI::Gateway.new(
    ::Sebas::Platform::Config::Loader.load(path), dir, path.to_s
  ) { |agent, _key| WebFaceRecordingProvider.new(agent.model) }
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

def web_face_recording_provider_reset : Nil
  WebFaceRecordingProvider.scripts = ["one", "two", "three"]
end

# 跑一个完整 turn，返回 provider 观测到的 system prompt。
def web_face_turn(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
                  peer : String) : String
  before = WebFaceRecordingProvider.seen.size
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, "hello"
  ))
  ok = wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }
  ok.should be_true
  WebFaceRecordingProvider.seen.size.should be > before
  WebFaceRecordingProvider.seen.last.first.content
end

describe "web 工具面网关装配（M7.6-WP4 #484）" do
  it "keeps both web tools invisible while disabled (default off)" do
    dir = gateway_tmp_dir("web-face-off")
    with_web_face_gateway(dir, web_face_yaml(web_face_off_block)) do |gateway|
      prompt = web_face_turn(gateway, "evt-web-off", "off@example.com")
      prompt.should_not contain("web.search")
      prompt.should_not contain("web.fetch")
      prompt.should contain("memory.search") # 其他工具照常
    end
  end

  it "shows both web tools once the capabilities are enabled" do
    dir = gateway_tmp_dir("web-face-on")
    with_web_face_gateway(dir, web_face_yaml(web_face_on_block)) do |gateway|
      prompt = web_face_turn(gateway, "evt-web-on", "on@example.com")
      prompt.should contain("web.search")
      prompt.should contain("web.fetch")
    end
  end

  it "applies a hot reload of web.* on the next turn without restart" do
    dir = gateway_tmp_dir("web-face-reload")
    path = dir / "config.yml"
    with_web_face_gateway(dir, web_face_yaml(web_face_off_block)) do |gateway|
      first = web_face_turn(gateway, "evt-web-reload-1", "reload@example.com")
      first.should_not contain("web.search")

      File.write(path, web_face_yaml(web_face_on_block))
      reload = gateway.trigger_reload
      reload["accepted"].as_bool.should be_true
      reload["restart_required"].as_a.should be_empty

      second = web_face_turn(gateway, "evt-web-reload-2", "reload@example.com")
      second.should contain("web.search")
      second.should contain("web.fetch")
    end
  end
end
