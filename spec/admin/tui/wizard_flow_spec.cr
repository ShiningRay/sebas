require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# New Agent 向导的端到端用例（M7.3-WP6 #434）：真实 gateway + IPC +
# `templates.list` / `agents.create`。离线用例证明不了「模板真的来自目录」
# 和「创建真的落到配置与磁盘」，所以这里按键 → 请求 → 回执 → 帧跑一遍。
def wizard_flow_yaml : String
  gw_random_port_yaml + "\n" + <<-YAML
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
end

# spec 是独立编译单元：不复用其他文件的 provider 常量。
class WizardFlowProvider < ::Sebas::Providers::Provider
  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def start_wizard_app(discovery_path : String, height : Int32 = 32)
  reader, writer = IO.pipe
  output = TuiScreenRecorder.new(columns: 110, rows: height + 8)
  result = Channel(Int32).new(1)
  spawn do
    result.send(::Sebas::Admin::TUI::App.run(discovery_path,
      stdin: reader, stdout: output, width: 110, height: height,
      reconcile_interval: 60.seconds, client_timeout: 10.seconds))
  end
  {result, writer, output}
end

module Sebas
  describe "TUI New Agent 向导（M7.3-WP6 #434）" do
    it "Ctrl-N 选模板、填 ID、创建后自动选中并切到 Agent Tab" do
      dir = gateway_tmp_dir("tui-wizard-flow")
      config_path = dir / "config.yaml"
      File.write(config_path, wizard_flow_yaml)

      # 模板来自模板库根（M10.5-WP2 #917：templates.list 只列模板库）
      FileUtils.mkdir_p(dir / "templates" / "alpha")
      File.write(dir / "templates" / "alpha" / "SOUL.md", "# Alpha\n")

      gateway = ::Sebas::Platform::CLI::Gateway.new(
        ::Sebas::Platform::Config::Loader.from_content(wizard_flow_yaml), dir, config_path.to_s) do |_agent, _key|
        WizardFlowProvider.new("fake/chat", "收到")
      end
      gateway.run

      result, input, output = start_wizard_app(gateway.ipc.discovery_path.to_s)
      wait_for(15.seconds) { output.current.includes?("Sebas TUI") }.should be_true

      # Ctrl-N：第一步列出模板目录
      input.print "\x0e"
      input.flush
      wait_for(10.seconds) { output.current.includes?("步骤 1/2 选择模板") }.should be_true
      output.current.includes?("alpha").should be_true
      output.current.includes?("以现有 Agent 为原型").should be_true

      # Enter 进第二步，输入 ID
      input.print "\r"
      input.flush
      wait_for(10.seconds) { output.current.includes?("步骤 2/2 填写身份") }.should be_true
      "beta".each_char do |char|
        input.print char
        input.flush
        sleep 20.milliseconds
      end
      wait_for(10.seconds) { output.current.includes?("beta") }.should be_true

      # Enter 创建：成功后状态行给回执，磁盘与配置都要真的落下去
      input.print "\r"
      input.flush
      wait_for(20.seconds) { output.current.includes?("已创建 Agent：beta（模板 alpha）") }.should be_true
      File.exists?(dir / "agents" / "beta" / "SOUL.md").should be_true
      File.read(config_path).includes?("beta:").should be_true
      # 左栏与 Tab：新 Agent 被选中且界面落在 Agent Tab
      wait_for(10.seconds) { output.current.includes?("beta") }.should be_true
      output.current.includes?("Agent").should be_true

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
