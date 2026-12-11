require "spec"
require "../../src/tools/registry"
require "../../src/tools/executor"
require "../../src/tools/command/command_tool"
require "../../src/agents/reception/reception"
require "../../src/orchestration/fork/capability"
require "../../src/channels/registry"

module Sebas::Tools::CommandRegistrySupport
  def self.config(**values) : ::Sebas::Platform::Config::CommandConfig
    ::Sebas::Platform::Config::CommandConfig.from_yaml(values.to_yaml)
  end
end

describe "command.exec 工具面装配（M8.4-WP3 #498）" do
  it "不进 Tools.default_registry" do
    Sebas::Tools.default_registry(::Sebas::Channels::Registry.new).find("command.exec").should be_nil
  end

  it "command.enabled=false 时不注册" do
    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Command.register_tool(registry, Sebas::Tools::CommandRegistrySupport.config(enabled: false))
    registry.find("command.exec").should be_nil
  end

  it "全局开但 agent tools.allow 未放行时被裁掉" do
    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(registry,
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), ["session.read"])
    registry.find("command.exec").should be_nil
  end

  it "显式放行或 * 时可见" do
    explicit = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(explicit,
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), ["command.exec"])
    explicit.find("command.exec").should_not be_nil

    wildcard = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(wildcard,
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), ["*"])
    wildcard.find("command.exec").should_not be_nil
  end

  it "reception 前台只读档不含 command.exec（越界负例）" do
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("command.exec").should be_false

    registry = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(registry,
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), ["*"])
    registry.names.reject { |name| Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?(name) }
      .each { |name| registry.unregister(name) }
    registry.find("command.exec").should be_nil
  end

  it "fork 未显式声明时默认只读档不含 command.exec（越界负例）" do
    Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY.includes?("command.exec").should be_false
    grant = Sebas::Orchestration::Fork::Capability.resolve(nil, ["*"])
    grant.effective.includes?("command.exec").should be_false
  end

  it "热更新后新装配看到新配置，在途工具保留自身快照" do
    # 新 turn：用新配置重新 apply_face 即生效
    enabled = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(enabled,
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), ["*"])
    enabled.find("command.exec").should_not be_nil

    disabled = Sebas::Tools::Registry.new
    Sebas::Tools::Command.apply_face(disabled,
      Sebas::Tools::CommandRegistrySupport.config(enabled: false), ["*"])
    disabled.find("command.exec").should be_nil

    # 在途调用：工具实例持有构造时的配置对象，不随全局配置替换而改变
    in_flight = Sebas::Tools::Command::CommandTool.new(
      Sebas::Tools::CommandRegistrySupport.config(enabled: true), Dir.tempdir)
    Sebas::Tools::CommandRegistrySupport.config(enabled: false)
    ctx = Sebas::Tools::ToolContext.new("agent:main:acc1:email:peer", "acc1", "evt-1",
      ::Sebas::Platform::Store::Store.new(
        Path[Dir.tempdir, "sebas-command-registry", Random::Secure.hex(4)] / "sebas.db"))
    in_flight.preflight(JSON.parse(%({"command": "echo"})), ctx).should be_nil
  end
end
