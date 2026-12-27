require "spec"
require "set"
require "../../src/sebas"
require "../../src/tools/view_projection"

private class Wp2McpFaceStub < Sebas::Tools::Tool
  def initialize(name : String, @description : String = "mcp stub")
    super(name, @description, Sebas::Tools::ReplaySemantics::Effectful,
      Sebas::Tools::Risk::High, Sebas::Tools::SideEffect::NetWrite)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("mcp-stub")
  end
end

private def wp2_face_config : Sebas::Platform::Config::Config
  Sebas::Platform::Config::Config.new
end

private def wp2_face_agent(allow : Array(String)?) : Sebas::Platform::Config::AgentConfig
  if allow
    rendered = allow.map(&.to_json).join(", ")
    Sebas::Platform::Config::AgentConfig.from_yaml("model: test\ntools:\n  allow: [#{rendered}]\n")
  else
    Sebas::Platform::Config::AgentConfig.from_yaml("model: test")
  end
end

module Sebas
  describe "Tools::Face MCP default-deny 投影（M12-WP2 #1017）" do
    it "allow=* 不隐式放行 MCP；显式完整名只对指定 Agent 可见" do
      mcp_tools = [
        Wp2McpFaceStub.new("mcp.srv.echo"),
        Wp2McpFaceStub.new("mcp.srv.other"),
      ] of Tools::Tool
      provider = ->(_reserved : Set(String)) { mcp_tools.dup }

      star_face = Tools::Face.build(
        Channels::Registry.new, nil, wp2_face_agent(nil), false,
        config: wp2_face_config, mcp_tools_provider: provider)
      star_face.names.should_not contain("mcp.srv.echo")
      star_face.names.should contain("session.read")
      star_excluded = star_face.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      star_excluded.should contain({"mcp.srv.echo", "mcp", "tools.allow"})
      star_excluded.should contain({"mcp.srv.other", "mcp", "tools.allow"})

      explicit_face = Tools::Face.build(
        Channels::Registry.new, nil, wp2_face_agent(["*", "mcp.srv.echo"]), false,
        config: wp2_face_config, mcp_tools_provider: provider)
      explicit_face.names.should contain("mcp.srv.echo")
      explicit_face.names.should_not contain("mcp.srv.other")
      explicit_face.names.should contain("session.read")
      explicit_excluded = explicit_face.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      explicit_excluded.should contain({"mcp.srv.other", "mcp", "tools.allow"})

      narrow_face = Tools::Face.build(
        Channels::Registry.new, nil, wp2_face_agent(["session.read", "mcp.srv.echo"]), false,
        config: wp2_face_config, mcp_tools_provider: provider)
      narrow_face.names.sort.should eq(["mcp.srv.echo", "session.read"])
      narrow_face.excluded.map { |entry| {entry.name, entry.source, entry.reason} }.should contain(
        {"message.send", "base", "tools.allow"})

      front_face = Tools::Face.build(
        Channels::Registry.new, nil, wp2_face_agent(["*", "mcp.srv.echo"]), true,
        config: wp2_face_config, mcp_tools_provider: provider)
      front_face.names.should eq(["session.read", "config.view_self"])
      front_face.excluded.map { |entry| {entry.name, entry.source, entry.reason} }.should contain(
        {"mcp.srv.echo", "mcp", "front_desk_narrowed"})
    end

    it "provider 收到内置保留名与插件保留名；与既有工具撞名的候选不覆盖" do
      seen_reserved = Set(String).new
      provider = ->(reserved : Set(String)) do
        reserved.each { |name| seen_reserved.add(name) }
        [
          Wp2McpFaceStub.new("mcp.srv.echo"),
          Wp2McpFaceStub.new("session.read", "conflicting stub"),
        ] of Tools::Tool
      end
      face = Tools::Face.build(
        Channels::Registry.new, nil, wp2_face_agent(["*", "mcp.srv.echo"]), false,
        config: wp2_face_config, extra_reserved_names: ["plugin.demo.act"],
        mcp_tools_provider: provider)
      seen_reserved.should contain("session.read")
      seen_reserved.should contain("plugin.demo.act")
      face.names.should contain("mcp.srv.echo")
      existing = face.effective.find("session.read") || raise "missing session.read"
      existing.description.should_not eq("conflicting stub")
      Tools::Face.source_of("mcp.srv.echo").should eq("mcp")
      Tools::ViewProjection.contract_source(Tools::Face::SOURCE_MCP).should eq("mcp")
    end
  end
end
