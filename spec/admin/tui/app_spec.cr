require "spec"
require "../../../src/platform/cli/gateway"
require "../../../src/admin/tui/app"
require "../../support/gateway_spec_helper"
require "../../support/tui_screen_helper"

# TUI 前端 e2e（M6.5-WP5 #268）：真实 gateway + IPC server + 注入终端 IO。
# 覆盖三件事，且刻意让两条数据路径互不掩盖：
# 1) 事件路径：把 tick 间隔拉到 60 秒，回复只能来自 `transcript.appended`；
# 2) 空闲不自退：把客户端读超时压到 500ms，空转 2 秒后界面仍须活着（超时不是断开）；
# 3) 对账路径：tick 压到 200ms，直接落库不广播的条目靠 `after_cursor` 补齐且只渲染一次。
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

# 启动一次界面；返回 {退出码 channel, 输入写入端, 输出缓冲}
def start_tui_app(discovery_path : String, interval : Time::Span, client_timeout : Time::Span,
                  height : Int32 = 24)
  reader, writer = IO.pipe
  output = TuiScreenRecorder.new(columns: 100, rows: height + 8)
  result = Channel(Int32).new(1)
  spawn do
    result.send(::Sebas::Admin::TUI::App.run(discovery_path,
      stdin: reader, stdout: output, width: 100, height: height,
      reconcile_interval: interval, client_timeout: client_timeout))
  end
  {result, writer, output}
end

# 当前屏面文本：无头后端只发差量字节，必须回放到虚拟屏幕再断言
def frame_text(output : TuiScreenRecorder) : String
  output.current
end

module Sebas
  describe "TUI 对话界面（M6.5-WP5 #268）" do
    it "列出会话、显示历史，发送后 agent 回复经事件入流，空闲不自退，q 退出" do
      dir = gateway_tmp_dir("tui-app")
      provider = TuiAppProvider.new("fake/chat", "界面回复")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_app_config, dir) { |_agent, _key| provider }
      gateway.run
      session = tui_app_session

      # 预登记 TUI 会话并造一条历史，验证首屏历史加载
      boot = ::Sebas::Admin::TUI::Client.new(gateway.ipc.discovery_path)
      boot.handshake.should_not be_nil
      ensured = boot.request("sessions.ensure", {"session_key" => ::JSON::Any.new(session)})
      ensured = ensured.should_not be_nil
      ensured["ok"].as_bool.should be_true
      gateway.store.append_transcript(session, "user", "历史消息")
      boot.close

      # tick 拉到 60 秒：这一阶段看到的回复只可能来自 `transcript.appended` 事件
      result, input, output = start_tui_app(gateway.ipc.discovery_path.to_s,
        60.seconds, 500.milliseconds)

      wait_for(15.seconds) { output.current.includes?(session) && output.current.includes?("[user] ") }.should be_true
      wait_for(15.seconds) { output.current.includes?("[user] 历史消息") }.should be_true

      input.print "你好界面试按键\r"
      input.flush
      wait_for(15.seconds) { output.current.includes?("[user] 你好界面试按键") }.should be_true
      wait_for(15.seconds) { output.current.includes?("[agent] 界面回复") }.should be_true
      provider.calls.should eq(1)

      # 空闲 2 秒（远大于 500ms 读超时）：仍应存活——读超时不是断开
      select
      when code = result.receive
        fail "空闲期间界面自行退出（退出码 #{code}）"
      when timeout 2.seconds
        nil
      end

      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
    end

    it "审批卡片模态：y 批准后工具继续，n 拒绝（M6.5-WP6 #269）" do
      dir = gateway_tmp_dir("tui-app-approval")
      provider = TuiAppProvider.new("fake/chat", "无")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_app_config, dir) { |_agent, _key| provider }
      gateway.run
      decisions = Channel(::Sebas::Orchestration::Approvals::Decision).new(2)

      result, input, output = start_tui_app(gateway.ipc.discovery_path.to_s,
        60.seconds, 500.milliseconds)
      wait_for(15.seconds) { output.current.includes?("Sebas TUI") }.should be_true

      # ① 批准：模态卡片出现 → y → 等待中的 request 返回 approved
      spawn do
        decisions.send(gateway.approvals.request("memory.save", %({"key":"k1"}), "run-1",
          false, "always", 60))
      end
      wait_for(15.seconds) { output.current.includes?("工具：memory.save") }.should be_true
      input.print "y"
      input.flush
      select
      when decision = decisions.receive
        decision.approved.should be_true
      when timeout 15.seconds
        fail "y 未在 15 秒内完成批准"
      end
      # 回执先显示「已批准」，随后被权威的 approval.decided 事件覆盖成「审批结果：通过」；
      # 两者都证明 approve 帧拿到了响应，而「审批提交失败」= 帧 id 与审批 id 撞车的回归信号。
      wait_for(10.seconds) { output.seen?("已批准 memory.save") }.should be_true
      wait_for(10.seconds) { output.current.includes?("审批结果：通过") }.should be_true
      output.current.includes?("审批提交失败").should be_false

      # ② 拒绝
      spawn do
        decisions.send(gateway.approvals.request("memory.save", %({"key":"k2"}), "run-2",
          false, "always", 60))
      end
      wait_for(15.seconds) { frame_text(output).includes?("工具：memory.save") }.should be_true
      input.print "n"
      input.flush
      select
      when decision = decisions.receive
        decision.approved.should be_false
      when timeout 15.seconds
        fail "n 未在 15 秒内完成拒绝"
      end

      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
    end

    it "静默丢事件（只落库不广播）靠周期对账补齐，且不重复渲染" do
      dir = gateway_tmp_dir("tui-app-reconcile")
      provider = TuiAppProvider.new("fake/chat", "对账回复")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_app_config, dir) { |_agent, _key| provider }
      gateway.run
      session = tui_app_session
      gateway.store.append_transcript(session, "user", "起点")

      result, input, output = start_tui_app(gateway.ipc.discovery_path.to_s,
        200.milliseconds, 5.seconds)
      wait_for(15.seconds) { output.current.includes?("[user] 起点") }.should be_true

      gateway.store.db.exec(
        "INSERT INTO transcripts (session_key, role, content, created_at) VALUES (?, ?, ?, ?)",
        session, "agent", "静默补齐", Time.utc.to_rfc3339)
      wait_for(15.seconds) { output.current.includes?("[agent] 静默补齐") }.should be_true

      # 无头后端是差量渲染：整屏回放后同一内容只能出现一次，确认补偿没有重复入流
      output.current.scan("[agent] 静默补齐").size.should eq(1)

      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
    end

    it "归档事件把会话推进 Archived 分区并转只读，输入保留但不能发送（M6.7-WP4 #413）" do
      dir = gateway_tmp_dir("tui-app-archive")
      provider = TuiAppProvider.new("fake/chat", "不应被调用")
      gateway = ::Sebas::Platform::CLI::Gateway.new(tui_app_config, dir) { |_agent, _key| provider }
      gateway.run
      session = tui_app_session
      gateway.store.append_transcript(session, "user", "归档前的一条")

      result, input, output = start_tui_app(gateway.ipc.discovery_path.to_s,
        300.milliseconds, 500.milliseconds)
      wait_for(15.seconds) { output.current.includes?("[user] 归档前的一条") }.should be_true
      input.print "草稿"
      input.flush
      wait_for(15.seconds) { output.current.includes?("草稿") }.should be_true

      # 归档：先把 SQLite 行改成 archived + 归档文件（与 GC 导出的 JSON 同 schema），
      # 再推 `event.session.archived` —— 生产顺序如此（库先归档、事件后到）。
      archive_dir = Path[dir] / "archive" / "tui"
      Dir.mkdir_p(archive_dir)
      archive_file = archive_dir / "operator.json"
      File.write(archive_file, [
        {"created_at" => "2026-12-04T00:00:00Z", "role" => "user", "content" => "归档前的一条"},
        {"created_at" => "2026-12-04T00:00:01Z", "role" => "agent", "content" => "归档文件里的一条"},
      ].to_json)
      gateway.store.db.exec("INSERT INTO sessions (session_key, agent_id, kind, status, last_active_at, created_at) VALUES (?, ?, ?, ?, ?, ?)",
        session, "main", "user", "active", "2026-12-04T00:00:00Z", "2026-12-04T00:00:00Z")
      gateway.store.db.exec("UPDATE sessions SET status = ?, archived_path = ? WHERE session_key = ?",
        "archived", "archive/tui/operator.json", session)
      gateway.ipc.tap.publish(::Sebas::Admin::IPC.event_line("session.archived", {
        "session_key"   => ::JSON::Any.new(session),
        "reason"        => ::JSON::Any.new("manual"),
        "archived_path" => ::JSON::Any.new("archive/tui/operator.json"),
      }))

      wait_for(15.seconds) { output.current.includes?("[ARCHIVED]") }.should be_true
      wait_for(15.seconds) { frame_text(output).includes?("[agent] 归档文件里的一条") }.should be_true
      frame = frame_text(output)
      # 左栏自 #430 起是 Agent 列表：会话被归档后 agent 仍在列表里（状态转 dormant），
      # 归档分区与 ▸ 的展开逻辑在 ConsoleState/SessionList 单测里覆盖（WP3 把它放回主区）
      frame.should contain(" Agents")
      frame.should contain("main (dormant)")
      frame.should contain("草稿")

      # 只读会话不接受打字：内容不变，状态行给出原因（#413 核验应修 ①）
      input.print "x"
      input.flush
      wait_for(10.seconds) do
        frame_text(output).includes?("只读：归档会话不接受新的输入")
      end.should be_true
      typed_frame = frame_text(output)
      typed_frame.should contain("草稿")
      typed_frame.should_not contain("草稿x")

      # 编辑键同样被挡：此前 Backspace/Delete/方向键能在只读会话里改草稿且无提示。
      # 断言「草稿」仍在——守卫一旦失效，Backspace 会把它删成「草」，这条即红。
      input.print "\u007F"
      input.flush
      sleep 500.milliseconds
      frame_text(output).should contain("草稿")

      # Enter：只读拦截，发不出去，但输入框内容保留
      input.print "\r"
      input.flush
      wait_for(10.seconds) { frame_text(output).includes?("只读：归档会话不接受新的输入") }.should be_true
      provider.calls.should eq(0)
      frame_text(output).should contain("草稿")

      # Ctrl-C 清空输入后 q 才退出（输入框非空时 q 是普通字符，M6.5-WP5 的口径）
      input.print "\u0003"
      input.flush
      sleep 500.milliseconds
      input.print "q"
      input.flush
      select
      when code = result.receive
        code.should eq(0)
      when timeout 10.seconds
        fail "q 未在 10 秒内退出"
      end
    end
  end
end
