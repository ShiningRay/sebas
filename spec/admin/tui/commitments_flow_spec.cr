require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../../src/admin/tui/client"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# Commitments Tab 的端到端用例（M7.3-WP5 #433）：真实 gateway + IPC + 四条读命令。
# 离线用例证明不了「Ctrl-T 切两次真的到 Commitments」「Enter 拉到的详情帧里字段
# 全在」，所以这里跑按键 → 请求 → 回执 → 帧的整条路径。
def commitments_flow_config : ::Sebas::Platform::Config::Config
  tail = <<-YAML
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
  ::Sebas::Platform::Config::Loader.from_content(gw_random_port_yaml + "\n" + tail)
end

# spec 是独立编译单元：不复用其他文件的 provider 常量。
class CommitmentsFlowProvider < ::Sebas::Providers::Provider
  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def start_commitments_app(discovery_path : String, height : Int32 = 30)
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
  describe "TUI Commitments Tab（M7.3-WP5 #433）" do
    it "列表接 commitments.list；过滤栏可见；Enter 拉详情后 Esc 回列表" do
      dir = gateway_tmp_dir("tui-commitments-flow")
      config_path = dir / "config.yaml"
      File.write(config_path, gw_random_port_yaml)
      gateway = ::Sebas::Platform::CLI::Gateway.new(commitments_flow_config, dir, config_path.to_s) do |_agent, _key|
        CommitmentsFlowProvider.new("fake/chat", "收到")
      end
      gateway.run

      # 两条承诺：ready（到期今日）与 dormant，用来验证排序（ready 在 dormant 前）
      # 与徽标文本。
      due = Time.utc.to_s("%Y-%m-%dT18:00:00Z")
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path.to_s)
      client.handshake.should_not be_nil
      ready = client.request("commitments.create",
        {"outcome" => JSON::Any.new("写周报"), "state" => JSON::Any.new("ready"),
         "due_at" => JSON::Any.new(due)})
      if ready.nil? || ready.try(&.["ok"]?).try(&.as_bool?) != true
        fail "commitments.create 失败：#{ready}"
      end
      dormant = client.request("commitments.create",
        {"outcome" => JSON::Any.new("旧承诺"), "state" => JSON::Any.new("dormant")})
      if dormant.nil? || dormant.try(&.["ok"]?).try(&.as_bool?) != true
        fail "commitments.create 失败：#{dormant}"
      end
      client.close

      result, input, output = start_commitments_app(gateway.ipc.discovery_path.to_s)
      wait_for(15.seconds) { output.current.includes?("Sebas TUI") }.should be_true

      # Agent → Today → Commitments（ConsoleTab 顺序）
      input.print "\x14"
      input.flush
      wait_for(10.seconds) { output.current.includes?("最后更新于") }.should be_true
      input.print "\x14"
      input.flush
      wait_for(15.seconds) { output.current.includes?("Commitments · 全部（2）") }.should be_true
      output.current.includes?("[ready]").should be_true
      output.current.includes?("[dormant]").should be_true
      output.current.includes?("写周报").should be_true
      output.current.includes?("旧承诺").should be_true
      # ready 在 dormant 之前（同屏顺序即排序）
      (output.current.index("写周报") || raise "帧里缺少写周报").should be < (output.current.index("旧承诺") || raise "帧里缺少旧承诺")

      # `/` 打开过滤栏，←→ 预览、Esc 取消
      input.print "/"
      input.flush
      wait_for(10.seconds) { output.current.includes?("选择过滤") }.should be_true
      input.print "\e[C"
      input.flush
      wait_for(10.seconds) { output.current.includes?("▸[active]") }.should be_true
      input.print "\e"
      input.flush
      wait_for(10.seconds) { output.current.includes?("[/] 过滤") }.should be_true

      # Enter 打开详情（读 commitments.get + checkpoints.list + deliveries.list）
      input.print "\r"
      input.flush
      wait_for(15.seconds) { output.current.includes?("承诺详情") }.should be_true
      output.current.includes?("关联 Session：未关联").should be_true
      output.current.includes?("最近 Checkpoint").should be_true
      output.current.includes?("最近 Delivery").should be_true

      # Esc 回列表
      input.print "\e"
      input.flush
      wait_for(10.seconds) { output.current.includes?("Commitments · 全部（2）") }.should be_true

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
