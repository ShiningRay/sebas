require "spec"
require "json"
require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/render"
require "../../../src/admin/tui/widget/process_panel"

# M8.5-WP5 #591：进程分区（左栏折叠计数 / 展开行 / 主区详情 / 终止确认）。
private def tui_process_payload(processes : Array(Hash(String, JSON::Any)),
                                finished : Array(Hash(String, JSON::Any)) = [] of Hash(String, JSON::Any)) : JSON::Any
  JSON::Any.new({
    "processes" => JSON::Any.new(processes.map { |item| JSON::Any.new(item) }),
    "finished"  => JSON::Any.new(finished.map { |item| JSON::Any.new(item) }),
  })
end

private def tui_process_entry(id : String, source : String = "tool", owner : String? = "agent:main:local:tui",
                              command : String = "/usr/bin/bash -lc echo") : Hash(String, JSON::Any)
  JSON.parse({
    "id"          => id,
    "source"      => source,
    "pid"         => 4242,
    "pgid_or_job" => "pgid:4242",
    "command"     => command,
    "cwd"         => "/tmp/ws",
    "owner"       => owner,
    "started_at"  => "2026-12-11T00:00:00Z",
    "timeout_ms"  => 120_000,
    "state"       => "running",
    "activity"    => "idle",
    "bytes_out"   => 128,
  }.to_json).as_h
end

private def tui_text(state : ::Sebas::Admin::TUI::ConsoleState, width : Int32 = 120) : String
  ::Sebas::Admin::TUI::Render.lines(state, width, 30).join('\n'.to_s)
end

describe "TUI 进程分区（M8.5-WP5 #591）" do
  it "默认折叠只占一行计数，无进程时显示 0 且不出空面板" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    text = tui_text(state)
    text.should contain("▸ Processes (0)")
    text.should_not contain("▾ Processes")

    state.apply_process_list(tui_process_payload([tui_process_entry("p1"), tui_process_entry("p2", "mcp")]))
    text = tui_text(state)
    text.should contain("▸ Processes (2)")
    # 折叠态不列行：可执行名只应出现在展开态
    text.should_not contain("bash")
  end

  it "Ctrl-P 展开后列出六项字段，owner 为 null 有明确占位" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.apply_process_list(tui_process_payload([
      tui_process_entry("p1"),
      tui_process_entry("p2", "mcp", owner: nil),
    ]))
    state.toggle_processes
    state.processes_expanded?.should be_true
    state.process_focus?.should be_true

    text = tui_text(state)
    text.should contain("▾ Processes (2)")
    text.should contain("bash")
    text.should contain("⇄")            # mcp 来源图标
    text.should contain("（无归属会话）")      # owner=null 占位
    text.should contain("/tmp/ws")      # cwd
    text.should contain("running/idle") # 状态
    text.should contain("›")            # 选中标

    state.toggle_processes
    state.processes_expanded?.should be_false
    state.process_focus?.should be_false
  end

  it "选中进程在主区显示七项详情，↑↓ 换选中项" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.apply_process_list(tui_process_payload([tui_process_entry("p1"), tui_process_entry("p2", "plugin")]))
    state.toggle_processes
    state.selected_process_id.should eq("p1")
    state.move_process(1)
    state.selected_process_id.should eq("p2")

    text = tui_text(state)
    text.should contain("进程 p2")
    text.should contain("命令行：/usr/bin/bash -lc echo")
    text.should contain("PID：4242")
    text.should contain("进程组 / Job：pgid:4242")
    text.should contain("启动时间：2026-12-11T00:00:00Z")
    text.should contain("已产生字节数（stdout+stderr）：128")
    text.should contain("超时预算：2m0s")
    text.should contain("状态：running/idle")
  end

  it "窄终端（< 80 列）折叠优先级：展开态也只留计数行" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.apply_process_list(tui_process_payload([tui_process_entry("p1")]))
    state.toggle_processes
    text = tui_text(state, 70)
    text.should contain("▾ Processes (1)")
    text.should_not contain("bash")
    # 80–99 列最多 3 行；上限口径单测
    ::Sebas::Admin::TUI::Widget::ProcessPanel.row_limit(70).should eq(0)
    ::Sebas::Admin::TUI::Widget::ProcessPanel.row_limit(90).should eq(3)
    ::Sebas::Admin::TUI::Widget::ProcessPanel.row_limit(120).should eq(6)
  end

  it "事件增量：started 插入、exited 移除并记入最近终态；快照对账收敛" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.process_started(JSON::Any.new(tui_process_entry("p1")))
    state.process_count.should eq(1)

    exit_payload = JSON.parse({
      "id"          => "p1",
      "source"      => "tool",
      "command"     => "/usr/bin/bash -lc echo",
      "exit_code"   => 0,
      "duration_ms" => 1500,
      "reason"      => "exited",
    }.to_json).as_h
    state.process_exited(JSON::Any.new(exit_payload)).should be_true
    state.process_count.should eq(0)
    state.finished_processes.size.should eq(1)
    state.finished_processes.first.reason.should eq("exited")

    # 快照对账：结构不符保留旧数据
    state.apply_process_list(JSON::Any.new("nope")).should be_false
    state.finished_processes.size.should eq(1)
  end

  it "终止确认：t 态下 y 才取走 id，n/Esc 只取消" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.apply_process_list(tui_process_payload([tui_process_entry("p1")]))
    state.toggle_processes
    state.begin_process_terminate.should be_true
    state.process_confirm?.should be_true
    state.cancel_process_terminate
    state.process_confirm?.should be_false
    state.take_process_terminate.should be_nil

    state.begin_process_terminate.should be_true
    state.take_process_terminate.should eq("p1")
    state.process_confirm?.should be_false
  end

  it "不改 M7.3 信息架构：三 Tab 仍在标题行下" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.apply_process_list(tui_process_payload([tui_process_entry("p1")]))
    lines = ::Sebas::Admin::TUI::Render.lines(state, 120, 30)
    lines[1].should contain("Agent")
    lines[1].should contain("Today")
    lines[1].should contain("Commitments")
  end
end
