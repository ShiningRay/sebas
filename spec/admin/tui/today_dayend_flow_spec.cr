require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../../src/admin/tui/client"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# Today Tab 的端到端用例（M7.3-WP4 #432）：真实 gateway + IPC + `today.view` /
# `today.dayend`。离线用例证明不了「开关 Tab 之后数据还在」和「提交真的落到
# 后端」，所以这里从头到尾跑一遍按键 → 请求 → 回执 → 帧。
def today_flow_config : ::Sebas::Platform::Config::Config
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

# spec 是独立编译单元：不复用其他文件的 provider 常量。
class TodayFlowProvider < ::Sebas::Providers::Provider
  def initialize(model : String, @reply : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    ::Sebas::Providers::Completion.new(@reply, nil)
  end
end

def start_today_app(discovery_path : String, height : Int32 = 30)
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
  describe "TUI Today Tab（M7.3-WP4 #432）" do
    it "六段视图接 today.view；Ctrl-D 退 Inbox 提交后条目移出今日任务" do
      dir = gateway_tmp_dir("tui-today-dayend")
      config_path = dir / "config.yaml"
      File.write(config_path, gw_random_port_yaml)
      gateway = ::Sebas::Platform::CLI::Gateway.new(today_flow_config, dir, config_path.to_s) do |_agent, _key|
        TodayFlowProvider.new("fake/chat", "收到")
      end
      gateway.run

      # 先造一条今日到期的 ready 承诺：Today 的「今日任务」段必须显示它
      # （create 只接受 dormant/needs_clarification/waiting_condition/ready 四态，
      # active 由执行侧推进，所以这里用 ready + 今日 due_at 落进 tasks 段）。
      due = Time.utc.to_s("%Y-%m-%dT18:00:00Z")
      client = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path.to_s)
      client.handshake.should_not be_nil
      created = client.request("commitments.create",
        {"outcome" => JSON::Any.new("写周报"), "state" => JSON::Any.new("ready"),
         "due_at" => JSON::Any.new(due)})
      if created.nil? || created.try(&.["ok"]?).try(&.as_bool?) != true
        fail "commitments.create 失败：#{created}"
      end
      client.close

      result, input, output = start_today_app(gateway.ipc.discovery_path.to_s)
      wait_for(15.seconds) { output.current.includes?("Sebas TUI") }.should be_true

      # Agent → Today（ConsoleTab 顺序：Agent → Today → Commitments）
      input.print "\x14"
      input.flush
      wait_for(10.seconds) { output.current.includes?("今日任务") }.should be_true
      wait_for(10.seconds) { output.current.includes?("写周报") }.should be_true
      output.current.includes?("最后更新于").should be_true
      output.current.includes?("无进行中事项").should be_true

      # Ctrl-D 打开日终表单，t → 退 Inbox，Enter 提交
      input.print "\x04"
      input.flush
      wait_for(10.seconds) { output.current.includes?("日终四操作") }.should be_true
      input.print "t"
      input.flush
      wait_for(10.seconds) { output.current.includes?("▸[T]退 Inbox") }.should be_true
      input.print "\r"
      input.flush
      wait_for(15.seconds) { output.current.includes?("日终操作已提交：退 Inbox") }.should be_true
      # 提交后强制刷新：条目已离开今日任务、进入 Inbox 段
      wait_for(15.seconds) { output.current.includes?("无今日任务") }.should be_true
      output.current.includes?("Inbox（1 项）").should be_true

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
