require "spec"
require "json"
require "../../src/tools/executor"
require "../../src/tools/command/command_tool"
require "../../src/orchestration/approvals/approvals"
require "../../src/platform/store/store"
require "../../src/channels/registry"

# 测试辅助（describe 块内不能声明方法）。
module Sebas::Tools::CommandApprovalSupport
  @@store : ::Sebas::Platform::Store::Store?

  def self.store : ::Sebas::Platform::Store::Store
    @@store ||= begin
      dir = Path[Dir.tempdir, "sebas-command-approval", Random::Secure.hex(4)]
      ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
    end
  end

  def self.config(**values) : ::Sebas::Platform::Config::CommandConfig
    ::Sebas::Platform::Config::CommandConfig.from_yaml(values.to_yaml)
  end

  def self.tool(config : ::Sebas::Platform::Config::CommandConfig) : Command::CommandTool
    Command::CommandTool.new(config, Dir.tempdir)
  end

  def self.executor(config : ::Sebas::Platform::Config::CommandConfig) : Executor
    registry = Registry.new
    registry.register(tool(config))
    Executor.new(registry, ::Sebas::Channels::Registry.new)
  end

  def self.ctx(center : ::Sebas::Orchestration::Approvals::Center?, unattended : Bool,
               mode : String) : ToolContext
    ToolContext.new("agent:main:acc1:email:peer", "acc1", "evt-1", store, nil, center,
      unattended, mode)
  end

  def self.wait_pending(center : ::Sebas::Orchestration::Approvals::Center,
                        seconds : Time::Span = 5.seconds) : ::Sebas::Orchestration::Approvals::Request?
    deadline = Time.instant + seconds
    until Time.instant > deadline
      pending = center.pending_requests
      return pending.first unless pending.empty?
      sleep 10.milliseconds
    end
    nil
  end
end

module Sebas::Tools
  describe "command.exec L3 审批接线（M8.4-WP3 #498）" do
    it "声明 Irreversible + High + Effectful，且不复用审批 memo" do
      tool = CommandApprovalSupport.tool(CommandApprovalSupport.config(enabled: true))
      tool.side_effect.should eq(SideEffect::Irreversible)
      tool.risk.should eq(Risk::High)
      tool.replay.should eq(ReplaySemantics::Effectful)
      tool.reuses_approval_memo?.should be_false
    end

    it "hardline 命中不产生审批请求（规则闸先于 Approvals::Center）" do
      center = ::Sebas::Orchestration::Approvals::Center.new(CommandApprovalSupport.store)
      executor = CommandApprovalSupport.executor(CommandApprovalSupport.config(enabled: true))
      # mode=off 会让 Center 直接放行；仍被 preflight 拒绝即证明闸在 Center 之前
      result = executor.run("command.exec",
        JSON.parse(%({"command": "rm", "args": ["-rf", "."]})),
        CommandApprovalSupport.ctx(center, unattended: false, mode: "off"))
      result.ok?.should be_false
      result.error.to_s.should contain("command denied")
      center.pending_requests.should be_empty
    end

    it "无人值守默认 deny，不因 command.enabled 放开" do
      center = ::Sebas::Orchestration::Approvals::Center.new(CommandApprovalSupport.store)
      executor = CommandApprovalSupport.executor(CommandApprovalSupport.config(enabled: true))
      result = executor.run("command.exec", JSON.parse(%({"command": "echo", "args": ["hi"]})),
        CommandApprovalSupport.ctx(center, unattended: true, mode: "manual"))
      result.ok?.should be_false
      result.error.to_s.should contain("unattended")
      center.pending_requests.should be_empty
    end

    it "审批 memo 不复用：同一命令重复调用仍需人工批准" do
      center = ::Sebas::Orchestration::Approvals::Center.new(CommandApprovalSupport.store)
      executor = CommandApprovalSupport.executor(CommandApprovalSupport.config(enabled: true))
      args = JSON.parse(%({"command": "sebas-nonexistent-command"}))
      done = Channel(ToolResult).new

      spawn { done.send(executor.run("command.exec", args, CommandApprovalSupport.ctx(center, false, "manual"))) }
      first = CommandApprovalSupport.wait_pending(center).should_not be_nil
      center.approve(first.id, "operator")
      done.receive.ok?.should be_false # 批准后走到 spawn 失败，不是 deny

      # 第二次：同参数同 run_id——若 memo 被复用会直接返回批准而不产生 pending
      spawn { done.send(executor.run("command.exec", args, CommandApprovalSupport.ctx(center, false, "manual"))) }
      second = CommandApprovalSupport.wait_pending(center).should_not be_nil
      center.deny(second.id, "operator")
      done.receive.error.to_s.should contain("approval denied")
    end

    it "审批卡摘要含完整命令行与 cwd；超长时标注仅可拒绝" do
      tool = CommandApprovalSupport.tool(CommandApprovalSupport.config(enabled: true))
      summary = tool.approval_summary(
        JSON.parse(%({"command": "rm", "args": ["-rf", "./build"], "cwd": "pkg"})))
      summary.should contain("cwd: pkg")
      summary.should contain("rm -rf ./build")
      long = tool.approval_summary(
        JSON.parse({command: "echo", args: ["x" * (Command::CommandTool::MAX_SUMMARY_CHARS + 10)]}.to_json))
      long.should contain(Command::CommandTool::DENY_ONLY_MARKER)
    end

    it "shell 未启用与白名单未放行都在审批前拒绝" do
      shell_tool = CommandApprovalSupport.tool(CommandApprovalSupport.config(enabled: true))
      ctx = CommandApprovalSupport.ctx(nil, false, "manual")
      shell_tool.preflight(JSON.parse(%({"command": "echo hi", "shell": true})), ctx)
        .to_s.should contain("shell_disabled")

      allow_tool = CommandApprovalSupport.tool(
        CommandApprovalSupport.config(enabled: true, allowed_commands: ["ls"]))
      allow_tool.preflight(JSON.parse(%({"command": "rm"})), ctx).to_s.should contain("not allowed")
    end
  end
end
