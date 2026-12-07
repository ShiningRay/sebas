require "spec"
require "../../../src/admin/tui/render"
require "../../../src/admin/tui/agent_editor"
require "../../../src/admin/tui/widget/agent_detail"

# Agent Tab（M7.3-WP3 #431）：元数据渲染、编辑草稿与 patch、按 Agent 过滤的
# Session 列表。这里只测纯逻辑与渲染层——IPC 往返由 app_spec 的端到端用例覆盖。
private def agent_tab_entry(agent_id : String, name : String = "", model : String = "fake/chat",
                            tags : Array(String) = ["eng"], status : Sebas::Admin::TUI::AgentStatus = Sebas::Admin::TUI::AgentStatus::Active)
  Sebas::Admin::TUI::AgentEntry.new(agent_id, name.empty? ? agent_id : name, "ops",
    tags, status, "", model: model)
end

private def agent_tab_session(agent_id : String, peer : String, section : Sebas::Admin::TUI::SessionSection = Sebas::Admin::TUI::SessionSection::Active,
                              status : String = "active", member : String? = nil)
  key = "agent:#{agent_id}:local:tui:#{peer}"
  Sebas::Admin::TUI::SessionEntry.new(key, "local/tui/#{peer}", "tui", status,
    "2026-12-04T00:00:00Z", section, nil, member)
end

private def agent_tab_state
  state = Sebas::Admin::TUI::ConsoleState.new
  state.agents = [agent_tab_entry("main", "Main", model: "deepseek-chat", tags: ["eng", "default"]),
                  agent_tab_entry("ops", "Ops")]
  state.sessions = [agent_tab_session("main", "operator"),
                    agent_tab_session("ops", "operator"),
                    agent_tab_session("main", "email-foo", section: Sebas::Admin::TUI::SessionSection::Archived,
                      status: "archived")]
  state
end

describe Sebas::Admin::TUI::AgentEditor do
  it "只把改过的字段放进 patch" do
    editor = Sebas::Admin::TUI::AgentEditor.new("main",
      {Sebas::Admin::TUI::AgentField::DisplayName => "Main",
       Sebas::Admin::TUI::AgentField::Model       => "fake/chat",
       Sebas::Admin::TUI::AgentField::Tags        => "eng",
       Sebas::Admin::TUI::AgentField::PersonaFile => ""})
    editor.patch.should be_nil
    editor.focus_field(Sebas::Admin::TUI::AgentField::DisplayName)
    editor.backspace
    editor.insert("x")
    patch = editor.patch || raise "缺少补丁"
    patch.keys.should eq(["display_name"])
    patch["display_name"].as_s.should eq("Maix")
  end

  it "tags 拆成数组并丢弃空元素，未改动时不提交" do
    editor = Sebas::Admin::TUI::AgentEditor.new("main",
      {Sebas::Admin::TUI::AgentField::DisplayName => "Main",
       Sebas::Admin::TUI::AgentField::Model       => "fake/chat",
       Sebas::Admin::TUI::AgentField::Tags        => "eng",
       Sebas::Admin::TUI::AgentField::PersonaFile => ""})
    editor.focus_field(Sebas::Admin::TUI::AgentField::Tags)
    editor.insert(", default")
    patch = editor.patch || raise "缺少补丁"
    patch["tags"].as_a.map(&.as_s).should eq(["eng", "default"])
    # 只多打一个逗号不算改动
    editor2 = Sebas::Admin::TUI::AgentEditor.new("main",
      {Sebas::Admin::TUI::AgentField::DisplayName => "Main",
       Sebas::Admin::TUI::AgentField::Model       => "fake/chat",
       Sebas::Admin::TUI::AgentField::Tags        => "eng",
       Sebas::Admin::TUI::AgentField::PersonaFile => ""})
    editor2.focus_field(Sebas::Admin::TUI::AgentField::Tags)
    editor2.insert(",")
    editor2.patch.should be_nil
  end

  it "persona_file 留空表示不改，填了才进 patch" do
    editor = Sebas::Admin::TUI::AgentEditor.new("main",
      {Sebas::Admin::TUI::AgentField::DisplayName => "Main",
       Sebas::Admin::TUI::AgentField::Model       => "fake/chat",
       Sebas::Admin::TUI::AgentField::Tags        => "eng",
       Sebas::Admin::TUI::AgentField::PersonaFile => ""})
    editor.focus_field(Sebas::Admin::TUI::AgentField::PersonaFile)
    editor.patch.should be_nil
    editor.insert("agents/main/SOUL.md")
    (editor.patch || raise "缺少补丁")["persona_file"].as_s.should eq("agents/main/SOUL.md")
  end

  it "↑↓ 在四个字段间夹紧，focus 不越界" do
    editor = Sebas::Admin::TUI::AgentEditor.for(agent_tab_entry("main"))
    editor.focused_field.display_name?.should be_true
    editor.move_focus(-5)
    editor.focused_field.display_name?.should be_true
    editor.move_focus(99)
    editor.focused_field.persona_file?.should be_true
  end
end

describe Sebas::Admin::TUI::ConsoleState do
  it "Ctrl-E 以选中 Agent 开编辑，取消后不留草稿" do
    state = agent_tab_state
    state.begin_agent_edit.should be_true
    state.agent_editing?.should be_true
    (state.agent_editor || raise "缺少编辑器").agent_id.should eq("main")
    state.cancel_agent_edit
    state.agent_editing?.should be_false
  end

  it "没有 Agent 时 Ctrl-E 不进入编辑" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.begin_agent_edit.should be_false
    state.agent_editing?.should be_false
  end

  it "只挑出选中 Agent 的会话" do
    state = agent_tab_state
    keys = state.selected_agent_sessions.map(&.session_key)
    keys.should eq(["agent:main:local:tui:operator", "agent:main:local:tui:email-foo"])
    state.select_agent("ops")
    state.selected_agent_sessions.map(&.session_key).should eq(["agent:ops:local:tui:operator"])
  end

  it "保存成功后按草稿更新左栏条目" do
    state = agent_tab_state
    state.begin_agent_edit
    editor = state.agent_editor || raise "缺少编辑器"
    editor.focus_field(Sebas::Admin::TUI::AgentField::DisplayName)
    editor.insert("!")
    editor.focus_field(Sebas::Admin::TUI::AgentField::Model)
    editor.insert("-v2")
    state.finish_agent_edit(["display_name", "model"])
    entry = state.selected_agent || raise "缺少选中 Agent"
    entry.display_name.should eq("Main!")
    entry.model.should eq("deepseek-chat-v2")
    state.agent_editing?.should be_false
  end
end

describe Sebas::Admin::TUI::Widget::AgentDetail do
  it "元数据区展示 display_name/model/tags，skills 如实标注未暴露" do
    state = agent_tab_state
    lines = Sebas::Admin::TUI::Widget::AgentDetail.render(state, 40, 12).map(&.text)
    lines[0].should contain "Main · ops"
    lines.join("\n").should contain "deepseek-chat"
    lines.join("\n").should contain "eng / default"
    lines.join("\n").should contain "skills:"
    lines.join("\n").should contain "未暴露"
  end

  it "Session 列表只列该 Agent 的会话，归档折叠后只剩标题" do
    state = agent_tab_state
    text = Sebas::Admin::TUI::Widget::AgentDetail.render(state, 40, 16).map(&.text).join("\n")
    text.should contain "Sessions (2)"
    text.should contain "local/tui/operator"
    text.should contain "Archived (1) · Ctrl-A"
    text.should_not contain "email-foo"
    state.toggle_archived
    expanded = Sebas::Admin::TUI::Widget::AgentDetail.render(state, 40, 16).map(&.text).join("\n")
    expanded.should contain "email-foo"
  end

  it "编辑态把焦点字段标出来，Esc 语义由 app 层负责" do
    state = agent_tab_state
    state.begin_agent_edit
    editor = state.agent_editor || raise "缺少编辑器"
    editor.focus_field(Sebas::Admin::TUI::AgentField::Model)
    editor.insert("-new")
    text = Sebas::Admin::TUI::Widget::AgentDetail.render(state, 40, 12).map(&.text).join("\n")
    text.should contain "▸model:"
    text.should contain "deepseek-chat-new"
    text.should contain "persona:"
  end

  it "顶部区块给对话流留出余量" do
    state = agent_tab_state
    Sebas::Admin::TUI::Widget::AgentDetail.height_for(state, 18).should eq(10)
    # 高度不足时至少保留元数据 6 行，不挤掉全部对话流
    Sebas::Admin::TUI::Widget::AgentDetail.height_for(state, 7).should eq(6)
  end
end
