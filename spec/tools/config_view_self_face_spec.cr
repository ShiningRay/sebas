# spec-external-ok: config.view_self 工具面/前台只读/allow 裁剪单测，纯内存配置与本地 Face
require "spec"
require "../../src/sebas"
require "../../src/tools/face"
require "../../src/platform/config/schema"
require "../../src/channels/registry"

private class ConfigViewForkStub < Sebas::Tools::Tool
  def initialize
    super("fork", "stub fork face", Sebas::Tools::ReplaySemantics::Safe, Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("stub")
  end
end

private def config_view_face_config(allow : Array(String)? = nil) : Sebas::Platform::Config::Config
  yaml = if allow
           <<-YAML
             command:
               enabled: true
             agents:
               main:
                 model: test
                 tools:
                   allow: [#{allow.join(", ")}]
             YAML
         else
           "command:\n  enabled: true\nagents:\n  main:\n    model: test\n"
         end
  Sebas::Platform::Config::Config.from_yaml(yaml)
end

private def config_view_face(allow : Array(String)? = nil, front_desk : Bool = false) : Sebas::Tools::Face
  config = config_view_face_config(allow)
  agent = config.agents["main"]
  Sebas::Tools::Face.build(
    Sebas::Channels::Registry.new, nil, agent, front_desk,
    config: config, fork_registrar: ->(registry : Sebas::Tools::Registry) do
    registry.register(ConfigViewForkStub.new)
    nil
  end)
end

describe "config.view_self 工具面接线（M12.9-WP2 #1165，契约 §5.2、§8 E6）" do
  it "E6 默认随工具面开启：出现在 Face 生效面，来源 config，ReadOnly 且不引入写能力" do
    face = config_view_face
    face.names.should contain("config.view_self")
    tool = face.effective.find("config.view_self") || raise "missing config.view_self"
    tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    tool.replay.should eq(Sebas::Tools::ReplaySemantics::Safe)
    tool.risk.should eq(Sebas::Tools::Risk::Low)
    Sebas::Tools::Face.source_of("config.view_self").should eq(Sebas::Tools::Face::SOURCE_CONFIG)
    Sebas::Tools::ViewProjection.contract_source(Sebas::Tools::Face::SOURCE_CONFIG).should eq("builtin")
    face.excluded.map(&.name).should_not contain("config.view_self")
  end

  it "E6 tools.allow 可裁剪 config.view_self：排除原因 tools.allow、来源 config；allow 放行则保留" do
    pruned = config_view_face(["session.read", "memory.search"])
    pruned.names.should_not contain("config.view_self")
    pruned.names.sort.should eq(["memory.search", "session.read"])
    excluded = pruned.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
    excluded.should contain({"config.view_self", "config", "tools.allow"})
    excluded.should contain({"file.write", "base", "tools.allow"})

    allowed = config_view_face(["config.view_self"])
    allowed.names.should eq(["config.view_self"])
    allowed.effective.names.should eq(["config.view_self"])
    allowed.effective.find("file.write").should be_nil
    allowed.excluded.map(&.name).should_not contain("config.view_self")
    allowed.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      .should contain({"session.read", "base", "tools.allow"})
  end

  it "E6 前台只读收窄保留 session.read 与 config.view_self，其余工具归 front_desk_narrowed，不授予写能力" do
    Sebas::Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("config.view_self").should be_true
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("file.write").should be_false
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("command.exec").should be_false
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("fork").should be_false

    front = config_view_face(front_desk: true)
    front.names.should eq(["session.read", "config.view_self"])
    front.effective.names.each do |name|
      tool = front.effective.find(name) || raise "missing #{name}"
      tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    end
    front.effective.find("file.write").should be_nil
    front.effective.find("message.send").should be_nil
    front.effective.find("command.exec").should be_nil
    front.effective.find("config.view_self").should_not be_nil

    excluded = front.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
    excluded.should_not contain({"config.view_self", "config", "front_desk_narrowed"})
    excluded.should contain({"message.send", "base", "front_desk_narrowed"})
    excluded.should contain({"file.write", "base", "front_desk_narrowed"})
    excluded.should contain({"fork", "fork", "front_desk_narrowed"})
  end

  it "E6 前台档仍受 tools.allow 约束：allow 不含 config.view_self 时记 tools.allow，含写工具也不放开" do
    pruned = config_view_face(["session.read"], front_desk: true)
    pruned.names.should eq(["session.read"])
    pruned.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      .should contain({"config.view_self", "config", "tools.allow"})

    narrowed = config_view_face(["config.view_self", "file.write", "command.exec"], front_desk: true)
    narrowed.names.should eq(["config.view_self"])
    narrowed.effective.find("file.write").should be_nil
    narrowed.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      .should contain({"file.write", "base", "front_desk_narrowed"})
    narrowed.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      .should contain({"command.exec", "command", "front_desk_narrowed"})
  end

  it "E6 既有工具面差集词表不回归：REASONS 闭集未扩，config.view_self 不进未装配差集" do
    Sebas::Tools::Face::REASONS.should eq(["tools.allow", "not_assembled", "plugin_disabled", "front_desk_narrowed"])
    face = config_view_face
    face.excluded.each { |entry| Sebas::Tools::Face::REASONS.should contain(entry.reason) }
    face.excluded.map { |entry| {entry.name, entry.reason} }
      .should_not contain({"config.view_self", "not_assembled"})
  end
end
