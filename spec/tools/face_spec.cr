require "spec"
require "../../src/sebas"

# 测试用工具：只用于 fork 面注册桩（真实 ForkTool 需要 store/provider 工厂）。
private class FaceStubTool < Sebas::Tools::Tool
  def initialize(name : String, @description : String)
    super(name, @description, Sebas::Tools::ReplaySemantics::Safe, Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("stub")
  end
end

private def face_config(yaml : String = "") : Sebas::Platform::Config::Config
  yaml.empty? ? Sebas::Platform::Config::Config.new : Sebas::Platform::Config::Config.from_yaml(yaml)
end

private def face_agent(allow : Array(String)? = nil) : Sebas::Platform::Config::AgentConfig
  if allow
    Sebas::Platform::Config::AgentConfig.from_yaml("model: test\ntools:\n  allow:\n    - #{allow.join("\n    - ")}\n")
  else
    Sebas::Platform::Config::AgentConfig.from_yaml("model: test")
  end
end

private def face_fork_registrar : Proc(Sebas::Tools::Registry, Nil)
  ->(registry : Sebas::Tools::Registry) do
    registry.register(FaceStubTool.new("fork", "stub fork face"))
    nil
  end
end

describe "工具面单点装配 Tools::Face（M9.3-WP1 #714）" do
  it "allow=* 且能力全关：未装配来源逐个进差集，reason=not_assembled" do
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, face_agent, false,
      config: face_config, fork_registrar: face_fork_registrar)

    face.names.should contain("session.read")
    face.names.should contain("message.send")
    face.names.should contain("skills.list")

    excluded = face.excluded.map { |entry| {entry.name, entry.reason} }
    excluded.should contain({"message_agent", "not_assembled"})
    excluded.should contain({"web.fetch", "not_assembled"})
    excluded.should contain({"web.search", "not_assembled"})
    excluded.should contain({"command.exec", "not_assembled"})
    face.excluded.map(&.reason).each { |reason| Sebas::Tools::Face::REASONS.should contain(reason) }
  end

  it "allow 白名单外的工具归 tools.allow，仍注册的来源如实给 source" do
    agent = face_agent(["session.read"])
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, agent, false,
      config: face_config, fork_registrar: face_fork_registrar)

    face.names.should eq(["session.read"])

    excluded = face.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
    excluded.should contain({"message.send", "base", "tools.allow"})
    excluded.should contain({"file.write", "base", "tools.allow"})
    excluded.should contain({"skills.list", "skills", "tools.allow"})
    excluded.should contain({"fork", "fork", "tools.allow"})
  end

  it "前端档只留 READ_ONLY_TOOLS（session.read + config.view_self），其余归 front_desk_narrowed" do
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, face_agent, true,
      config: face_config, fork_registrar: face_fork_registrar)

    face.names.should eq(["session.read", "config.view_self"])

    excluded = face.excluded.map { |entry| {entry.name, entry.reason} }
    excluded.should contain({"fork", "front_desk_narrowed"})
    excluded.should contain({"message.send", "front_desk_narrowed"})
    # 未装配的来源仍按 not_assembled 解释，不被前台档覆盖
    excluded.should contain({"command.exec", "not_assembled"})
  end

  it "command.enabled=true 后 command.exec 进入有效面，不再出现在差集" do
    config = face_config("command:\n  enabled: true\n")
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, face_agent, false,
      config: config, fork_registrar: face_fork_registrar)

    face.names.should contain("command.exec")
    face.excluded.map(&.name).should_not contain("command.exec")
  end

  it "差集条目可 JSON 序列化（供 tools.list 回执）" do
    face = Sebas::Tools::Face.build(
      Sebas::Channels::Registry.new, nil, face_agent(["session.read"]), false,
      config: face_config, fork_registrar: face_fork_registrar)

    payload = face.excluded.map(&.to_h)
    payload.first["name"].should_not be_empty
    payload.first["source"].should_not be_empty
    payload.first["reason"].should_not be_empty
  end
end
