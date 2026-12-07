require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# Agent Tab 编辑模式的端到端用例（M7.3-WP3 #431）：真实 gateway + IPC +
# `agents.update` 写配置。这里验证「按键 → 草稿 → 帧 → 配置落盘」这一整条，
# 而不是只测渲染——编辑模式最容易离线通过、联机失联的地方就在这一跳。
def agent_edit_config : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
    channels:
      tui:
        accounts:
          - id: local
    agents:
      main:
        model: fake/chat
        display_name: Main
    bindings:
      - { channel: tui, account: local, peer: operator, agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

# 与 app_spec 的 TuiAppProvider 同形，但本文件是独立编译单元——
# 直接复用会拿不到那个常量（spec 之间不共享类型）。
class AgentEditProvider < ::Sebas::Providers::Provider
  getter calls : Int32 = 0

  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls += 1
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def start_agent_edit_app(discovery_path : String, height : Int32 = 24)
  reader, writer = IO.pipe
  output = TuiScreenRecorder.new(columns: 100, rows: height + 8)
  result = Channel(Int32).new(1)
  spawn do
    result.send(::Sebas::Admin::TUI::App.run(discovery_path,
      stdin: reader, stdout: output, width: 100, height: height,
      reconcile_interval: 60.seconds, client_timeout: 10.seconds))
  end
  {result, writer, output}
end

module Sebas
  describe "TUI Agent Tab 编辑模式（M7.3-WP3 #431）" do
    it "Ctrl-E 进编辑 → 改名 → Enter 保存后 agents.update 真的写配置" do
      dir = gateway_tmp_dir("tui-agent-edit")
      yaml = <<-YAML
        gateway:
          http: { port: 0 }
          ipc: { port: 0 }
        channels:
          tui:
            accounts:
              - id: local
        agents:
          main:
            model: fake/chat
            display_name: Main
        bindings:
          - { channel: tui, account: local, peer: operator, agent: main }
        YAML
      config_path = dir / "config.yaml"
      File.write(config_path, yaml)

      gateway = ::Sebas::Platform::CLI::Gateway.new(agent_edit_config, dir, config_path.to_s) do |_agent, _key|
        AgentEditProvider.new("fake/chat", "无")
      end
      gateway.run

      result, input, output = start_agent_edit_app(gateway.ipc.discovery_path.to_s)
      wait_for(15.seconds) { output.current.includes?("Sebas TUI") }.should be_true
      # 顶部元数据区出现，说明 Agent Tab 用的是 #431 的区块
      wait_for(15.seconds) { output.current.includes?("persona:") }.should be_true
      output.current.includes?("fake/chat").should be_true

      # 选中 display_name 字段（focus 默认就在它上面）后追加字符
      input.print "\x05" # Ctrl-E
      input.flush
      wait_for(10.seconds) { output.current.includes?("Enter 保存") }.should be_true
      input.print "!"
      input.flush
      wait_for(10.seconds) { output.current.includes?("Main!") }.should be_true

      input.print "\r" # Enter → agents.update
      input.flush
      wait_for(15.seconds) { output.current.includes?("已保存") }.should be_true
      # 服务端真写了配置：文件内容变化 + 内存配置同步
      File.read(config_path).should contain "Main!"
      gateway.config.agents["main"].display_name.as(String).should eq("Main!")

      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
      gateway.shutdown
    end

    it "Esc 取消编辑不提交；无改动直接 Enter 也不发请求" do
      dir = gateway_tmp_dir("tui-agent-edit-cancel")
      yaml = <<-YAML
        gateway:
          http: { port: 0 }
          ipc: { port: 0 }
        channels:
          tui:
            accounts:
              - id: local
        agents:
          main:
            model: fake/chat
            display_name: Main
        bindings:
          - { channel: tui, account: local, peer: operator, agent: main }
        YAML
      config_path = dir / "config.yaml"
      File.write(config_path, yaml)
      gateway = ::Sebas::Platform::CLI::Gateway.new(agent_edit_config, dir, config_path.to_s) do |_agent, _key|
        AgentEditProvider.new("fake/chat", "无")
      end
      gateway.run

      result, input, output = start_agent_edit_app(gateway.ipc.discovery_path.to_s)
      wait_for(15.seconds) { output.current.includes?("persona:") }.should be_true

      input.print "\x05"
      input.flush
      wait_for(10.seconds) { output.current.includes?("Enter 保存") }.should be_true
      input.print "X"
      input.flush
      wait_for(10.seconds) { output.current.includes?("MainX") }.should be_true
      input.print "\e" # Esc → 取消
      input.flush
      wait_for(10.seconds) { output.current.includes?("已取消编辑") }.should be_true
      File.read(config_path).should_not contain "MainX"
      gateway.config.agents["main"].display_name.as(String).should eq("Main")

      # 再进编辑但什么都不改：Enter 不应发 agents.update
      input.print "\x05"
      input.flush
      wait_for(10.seconds) { output.current.includes?("Enter 保存") }.should be_true
      input.print "\r"
      input.flush
      wait_for(10.seconds) { output.current.includes?("没有改动") }.should be_true

      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
      gateway.shutdown
    end
  end
end
