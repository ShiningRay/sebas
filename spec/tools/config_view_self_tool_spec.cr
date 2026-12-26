# spec-external-ok: config.view_self 工具单测，纯内存配置/Skill 与临时 SQLite，不访问外部服务
require "spec"
require "json"
require "file_utils"
require "random/secure"
require "log"
require "../../src/tools/config_view_self_tool"
require "../../src/tools/executor"
require "../../src/agents/self_config_view"
require "../../src/agents/identity_prompt"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/channels/registry"

private def config_view_tool_yaml : String
  <<-YAML
    providers:
      deepseek:
        base_url: https://relay.example-secret.invalid/v1
        protocol: openai-compatible
        api_key: ${CONFIG_VIEW_TEST_KEY}
      openai:
        base_url: https://openai.example-secret.invalid/v1
        protocol: openai-compatible
        api_key: literal-key-not-for-output
    gateway:
      memory:
        inject: { enabled: false, soul: 3000 }
      compaction:
        token: { ratio: 0.75, context_window: 16000 }
    agents:
      main:
        provider: deepseek
        model: deepseek-chat
        display_name: Main Agent
        tools:
          allow: [session.read, config.view_self]
        skills: [zeta, alpha]
      other:
        provider: openai
        model: openai/gpt-4o-mini
        display_name: Other Agent
        category: other-private-category
        tools: { allow: [file.write] }
        skills: [other-private-skill]
    YAML
end

private def config_view_tool_config : Sebas::Platform::Config::Config
  env = ->(key : String) : String? { key == "CONFIG_VIEW_TEST_KEY" ? "env-secret-value-for-test" : nil }
  Sebas::Platform::Config::Loader.from_content(config_view_tool_yaml, env_lookup: env)
end

private def config_view_tool_face(config : Sebas::Platform::Config::Config,
                                  agent_id : String = "main") : Sebas::Tools::Face
  agent = config.agents[agent_id]
  allow = agent.tools.try(&.allow) || ["*"]
  Sebas::Tools::Face.build_with_allow(
    Sebas::Channels::Registry.new, nil, allow, agent_id == "reception",
    config: config, skills_root: nil)
end

private def config_view_tool_skills : Array(Sebas::Agents::Skills::Skill)
  [
    Sebas::Agents::Skills::Skill.new("zeta", "zeta", "zeta body", "/private/zeta/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha", "alpha body", "/private/alpha/SKILL.md"),
  ]
end

private def config_view_tool_context(session_key : String = "agent:main:acc:email:peer",
                                     event_id : String = "evt-1:r1") : Sebas::Tools::ToolContext
  dir = Path[Dir.tempdir, "sebas-config-view-self-spec", Random::Secure.hex(5)]
  FileUtils.mkdir_p(dir)
  store = Sebas::Platform::Store::Store.new(dir / "sebas.db")
  Sebas::Tools::ToolContext.new(session_key, "acc", event_id, store)
end

private def config_view_tool_bound(agent_id : String = "main",
                                   turn_id : String = "turn:evt-1",
                                   provider_secret_status : String = "configured",
                                   calls : Array(String)? = nil) : {Sebas::Tools::ConfigViewSelfTool, Sebas::Platform::Config::Config}
  config = config_view_tool_config
  agent = config.agents[agent_id]
  resolution = Sebas::Agents::IdentityPrompt.resolution_for(config, agent)
  face = config_view_tool_face(config, agent_id)
  visible = if agent.skills.nil?
              nil
            elsif agent_id == "main"
              config_view_tool_skills
            else
              [] of Sebas::Agents::Skills::Skill
            end
  tool = Sebas::Tools::ConfigViewSelfTool.new
  builder = -> do
    calls.try(&.push("called"))
    Sebas::Agents::SelfConfigView.project(
      config, agent_id,
      resolution: resolution, face: face, skills_visible: visible,
      provider_secret_status: provider_secret_status)
  end
  tool.bind_turn(agent_id, turn_id, builder)
  {tool, config}
end

private def config_view_tool_json(result : Sebas::Tools::ToolResult) : JSON::Any
  JSON.parse(result.output)
end

private def config_view_tool_audit(source : String = "sebas.tools.config_view_self", &)
  backend = ::Log::MemoryBackend.new
  begin
    ::Log.builder.bind(source, ::Log::Severity::Info, backend)
    yield
  ensure
    ::Log.builder.unbind(source, ::Log::Severity::Info, backend)
  end
  backend.entries.dup
end

describe "config.view_self 工具（M12.9-WP2 #1165，契约 agent-config-self-view.md §5、§8 E5–E7）" do
  it "E5 只读工具元数据与默认注册：Safe/Low/ReadOnly、来源 config、无写能力" do
    tool = Sebas::Tools::ConfigViewSelfTool.new
    tool.name.should eq("config.view_self")
    tool.replay.should eq(Sebas::Tools::ReplaySemantics::Safe)
    tool.risk.should eq(Sebas::Tools::Risk::Low)
    tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    Sebas::Tools::Face.source_of("config.view_self").should eq("config")
    Sebas::Tools::Face::CONFIG_TOOLS.should eq(["config.view_self"])

    registry = Sebas::Tools.default_registry(Sebas::Channels::Registry.new)
    registered = registry.find("config.view_self") || raise "config.view_self not registered"
    registered.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    registry.find("config.update_self").should be_nil
  end

  it "E5 无参默认返回完整 SelfConfigView 投影，目标身份来自绑定 turn，无秘密/其他 agent/base_url" do
    tool, _config = config_view_tool_bound
    ctx = config_view_tool_context
    result = tool.run(JSON.parse("{}"), ctx)
    result.ok?.should be_true
    payload = config_view_tool_json(result)

    payload["schema_version"].as_i.should eq(1)
    payload["agent_id"].as_s.should eq("main")
    payload.as_h.keys.sort!.should eq(["agent_id", "limits", "model", "schema_version", "skills", "tools"])
    payload["model"]["model"].as_s.should eq("deepseek-chat")
    payload["model"]["provider"].as_s.should eq("deepseek")
    payload["model"]["api_key"]["status"].as_s.should eq("configured")
    payload["skills"]["allowlist"].as_a.map(&.as_s).should eq(["zeta", "alpha"])
    payload["tools"]["effective"].as_a.map(&.as_s).should contain("config.view_self")

    raw = result.output
    raw.should_not contain("relay.example-secret.invalid")
    raw.should_not contain("openai.example-secret.invalid")
    raw.should_not contain("literal-key-not-for-output")
    raw.should_not contain("env-secret-value-for-test")
    raw.should_not contain("Other Agent")
    raw.should_not contain("other-private-category")
    raw.should_not contain("other-private-skill")
    raw.should_not contain("base_url")
    raw.should_not contain("CONFIG_VIEW_TEST_KEY")
  end

  it "E5 section 仅接受四分区枚举：选中分区返回版本/自身 id/该分区，其余分区不返回" do
    tool, _config = config_view_tool_bound
    ctx = config_view_tool_context

    %w[model limits tools skills].each do |section|
      result = tool.run(JSON.parse({"section" => section}.to_json), ctx)
      result.ok?.should be_true
      payload = config_view_tool_json(result)
      payload.as_h.keys.sort!.should eq(["agent_id", section, "schema_version"].sort!)
      payload.as_h.has_key?("section").should be_false
    end

    model = config_view_tool_json(tool.run(JSON.parse(%({"section":"model"})), ctx))
    model["model"].as_h.keys.sort!.should contain("sources")
    model["agent_id"].as_s.should eq("main")
  end

  it "E5 非法/未知 section、非对象与 agent_id/path/raw 等参数均结构化拒绝且不调用投影器" do
    calls = [] of String
    tool, _config = config_view_tool_bound(calls: calls)
    ctx = config_view_tool_context

    bad_inputs = [
      %({"section":"unknown"}),
      %({"section":123}),
      %({"section":null}),
      %({"section":""}),
      %({"agent_id":"other"}),
      %({"path":"/etc/passwd"}),
      %({"raw":true}),
      %({"section":"model","agent_id":"other"}),
      %({"section":"model","extra":1}),
      %([]),
    ]
    bad_inputs.each do |json|
      result = tool.run(JSON.parse(json), ctx)
      result.ok?.should be_false
      result.code.should eq("invalid_args")
      result.category.should eq(Sebas::Tools::ErrorCategory::Permanent)
      result.error.to_s.should_not contain("other-private")
    end
    calls.should be_empty
  end

  it "E5 未绑定 turn 上下文 fail-closed；session_key agent 与 turn 身份不一致拒绝且不投影" do
    calls = [] of String
    unbound = Sebas::Tools::ConfigViewSelfTool.new
    ctx = config_view_tool_context
    unbound.run(JSON.parse("{}"), ctx).code.should eq("context_unavailable")

    tool, _config = config_view_tool_bound(calls: calls)
    mismatched = config_view_tool_context("agent:other:acc:email:peer")
    result = tool.run(JSON.parse(%({"section":"model"})), mismatched)
    result.ok?.should be_false
    result.code.should eq("scope_denied")
    result.category.should eq(Sebas::Tools::ErrorCategory::Permanent)
    result.output.should be_empty
    calls.should be_empty
  end

  it "E5 不同 agent 绑定只返回各自投影；other 的视图不含 main 的信息" do
    other_tool, _config = config_view_tool_bound("other")
    other_ctx = config_view_tool_context("agent:other:acc:email:peer")
    result = other_tool.run(JSON.parse("{}"), other_ctx)
    result.ok?.should be_true
    payload = config_view_tool_json(result)
    payload["agent_id"].as_s.should eq("other")
    payload["model"]["model"].as_s.should eq("gpt-4o-mini")
    result.output.should_not contain("Main Agent")
    result.output.should_not contain("deepseek-chat")
    result.output.should_not contain("zeta")
  end

  it "E7 成功/分区/非法调用均写审计：agent/session/turn/工具名/分区/状态，且不含视图内容或秘密" do
    tool, _config = config_view_tool_bound
    ctx = config_view_tool_context(event_id: "evt-audit:r1")
    entries = config_view_tool_audit do
      tool.run(JSON.parse("{}"), ctx).ok?.should be_true
      tool.run(JSON.parse(%({"section":"tools"})), ctx).ok?.should be_true
      tool.run(JSON.parse(%({"section":"bogus"})), ctx).ok?.should be_false
    end

    entries.size.should eq(3)
    messages = entries.map(&.message)
    messages[0].should contain("agent=main")
    messages[0].should contain("session=agent:main:acc:email:peer")
    messages[0].should contain("turn=turn:evt-1")
    messages[0].should contain("tool=config.view_self")
    messages[0].should contain("section=default")
    messages[0].should contain("status=ok")
    messages[1].should contain("section=tools")
    messages[1].should contain("status=ok")
    messages[2].should contain("section=invalid")
    messages[2].should contain("status=invalid_args")
    messages.each do |message|
      message.should_not contain("schema_version")
      message.should_not contain("deepseek-chat")
      message.should_not contain("secret")
      message.should_not contain("Main Agent")
    end
  end

  it "E7 投影器异常 fail-closed 且错误/日志不回显异常内容；审计记 view_unavailable" do
    tool = Sebas::Tools::ConfigViewSelfTool.new
    builder = Proc(Hash(String, JSON::Any)).new do
      raise "projection blew up: literal-key-not-for-output"
    end
    tool.bind_turn("main", "turn:evt-fail", builder)
    ctx = config_view_tool_context
    entries = config_view_tool_audit do
      result = tool.run(JSON.parse("{}"), ctx)
      result.ok?.should be_false
      result.code.should eq("view_unavailable")
      result.error.to_s.should_not contain("literal-key-not-for-output")
      result.output.should be_empty
    end
    audit_entries = entries.select(&.message.includes?("audit agent="))
    audit_entries.size.should eq(1)
    audit_entries.first.message.should contain("status=view_unavailable")
    entries.each { |entry| entry.message.should_not contain("literal-key-not-for-output") }
  end
end
