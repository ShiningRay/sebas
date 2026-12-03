require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../support/gateway_spec_helper"

# TUI 前端 e2e（M6.5-WP5 #268）：真实 gateway + IPC server + 注入终端 IO。
# 覆盖会话列表、历史加载、发送后 agent 回复入流、静默丢事件靠周期对账补齐、q 退出。
class TuiAppProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def tui_app_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
    bindings:
      - { channel: tui, account: local, peer: operator, agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

def tui_app_session : String
  "agent:main:local:tui:operator"
end

module Sebas
  describe "TUI 对话界面（M6.5-WP5 #268）" do
    it "列出会话、显示历史，发送后 agent 回复入流，静默丢事件靠对账补齐，q 退出" do
      dir = gateway_tmp_dir("tui-app")
      provider = TuiAppProvider.new("fake/chat", "界面回复")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_app_config, dir) { |_agent, _key| provider }
      gateway.run
      session = tui_app_session

      # 预登记 TUI 会话并造一条历史，验证首屏历史加载
      boot = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      boot.handshake.should_not be_nil
      ensured = boot.request("sessions.ensure", {"session_key" => ::JSON::Any.new(session)})
      ensured.should_not be_nil
      ensured = ensured.should_not be_nil
      ensured["ok"].as_bool.should be_true
      gateway.store.append_transcript(session, "user", "历史消息")
      boot.close

      input_reader, input_writer = IO.pipe
      output = IO::Memory.new
      result = Channel(Int32).new(1)
      spawn do
        result.send(::Sebas::Admin::TUI::App.run(gateway.ipc.discovery_path.to_s,
          stdin: input_reader, stdout: output, width: 100, height: 24,
          reconcile_interval: 300.milliseconds))
      end

      wait_for(15.seconds) { output.to_s.includes?("Sessions") && output.to_s.includes?(session) }
      wait_for(15.seconds) { output.to_s.includes?("[user] 历史消息") }

      input_writer.print "你好界面试按键\r"
      input_writer.flush
      wait_for(15.seconds) { output.to_s.includes?("[user] 你好界面试按键") }
      wait_for(15.seconds) { output.to_s.includes?("[agent] 界面回复") }
      provider.calls.should eq(1)

      # 静默丢事件：直接落库不发事件，靠周期对账按游标补齐
      gateway.store.db.exec(
        "INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
        session, "agent", "静默补齐", Time.utc.to_rfc3339)
      wait_for(15.seconds) { output.to_s.includes?("[agent] 静默补齐") }
      # 每次重绘输出整帧；只检查最后一帧，确认补偿后不重复渲染
      last_frame = output.to_s.split("\e[H\e[2J").last
      last_frame.scan("[agent] 界面回复").size.should eq(1)
      last_frame.scan("[agent] 静默补齐").size.should eq(1)

      input_writer.print "q"
      input_writer.flush
      exit_code = result.receive
      exit_code.should eq(0)
    end
  end
end
