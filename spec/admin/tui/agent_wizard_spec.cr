require "spec"
require "../../../src/admin/tui/agent_wizard"
require "../../../src/admin/tui/agent_roster"

# New Agent 向导的离线用例（M7.3-WP6 #434）：两步状态机、ID 与可选字段校验、
# 冲突判定与请求参数形状。端到端（真 gateway + IPC）见 wizard_flow_spec.cr。
private def wizard_entry(agent_id : String) : ::Sebas::Admin::TUI::AgentEntry
  ::Sebas::Admin::TUI::AgentEntry.new(agent_id, agent_id, "general", Array(String).new,
    ::Sebas::Admin::TUI::AgentStatus::Idle, "2026-12-07T08:00:00Z")
end

describe ::Sebas::Admin::TUI::AgentWizard do
  it "第一步列出模板并可用 ↑↓ 移动，Enter 进第二步" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha", "beta"])
    wizard.step.template?.should be_true
    wizard.template.should eq "alpha"
    wizard.move(1)
    wizard.template.should eq "beta"
    wizard.move(5)
    wizard.template.should eq "beta"
    wizard.next_step.should be_true
    wizard.step.identity?.should be_true
    wizard.focus.id?.should be_true
    wizard.identity_step?.should be_true
  end

  it "模板为空时不可进入第二步并给出原因" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open([] of String)
    wizard.next_step.should be_false
    wizard.error.to_s.should contain "templates"
    wizard.template.should be_nil
  end

  it "第二步 Esc 回第一步，不销毁已选模板" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.next_step
    wizard.back_step
    wizard.step.template?.should be_true
    wizard.template.should eq "alpha"
    wizard.error.should be_nil
  end

  it "ID 校验：空、大写、下划线、超长、坏首字符都被拒绝" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.next_step

    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_false
    wizard.error.to_s.should contain "不能为空"

    "Ops".each_char { |char| wizard.insert(char) }
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_false
    wizard.error.to_s.should contain "小写字母"

    wizard.backspace
    wizard.insert('-')
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_false

    70.times { wizard.insert('a') }
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_false
    wizard.error.to_s.should contain "最长 64"
  end

  it "ID 与现有 agent 冲突时给出改名提示" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.next_step
    "ops".each_char { |char| wizard.insert(char) }
    wizard.validate([wizard_entry("ops")]).should be_false
    wizard.error.to_s.should contain "已存在"
    wizard.validate([wizard_entry("main")]).should be_true
    wizard.error.should be_nil
  end

  it "Tab 首次展开可选字段并落到 display_name，再 Tab 循环" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.next_step
    wizard.expanded?.should be_false
    wizard.move_focus(1)
    wizard.expanded?.should be_true
    wizard.focus.display_name?.should be_true
    wizard.move_focus(1)
    wizard.focus.model?.should be_true
    wizard.move_focus(1)
    wizard.focus.tags?.should be_true
    wizard.move_focus(1)
    wizard.focus.id?.should be_true
    wizard.toggle_expanded
    wizard.expanded?.should be_false
    wizard.focus.id?.should be_true
  end

  it "可选字段只接受合法 tag，请求参数只带非空值" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.next_step
    "ops".each_char { |char| wizard.insert(char) }
    wizard.move_focus(1)
    "运维".each_char { |char| wizard.insert(char) }
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_true

    params = wizard.params
    params["agent_id"].as_s.should eq "ops"
    params["template"].as_s.should eq "alpha"
    params["display_name"].as_s.should eq "运维"
    params.has_key?("tags").should be_false

    wizard.move_focus(1)
    wizard.move_focus(1)
    "a,b , c".each_char { |char| wizard.insert(char) }
    wizard.tags_value.should eq ["a", "b", "c"]
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_true
    wizard.params["tags"].as_a.map(&.as_s).should eq ["a", "b", "c"]

    wizard.backspace
    wizard.insert('A')
    wizard.validate([] of ::Sebas::Admin::TUI::AgentEntry).should be_false
    wizard.error.to_s.should contain "tag 不合法"
  end

  it "服务端错误原话留在向导里" do
    wizard = ::Sebas::Admin::TUI::AgentWizard.open(["alpha"])
    wizard.report_error("template not found: alpha")
    wizard.error.should eq "template not found: alpha"
  end
end
