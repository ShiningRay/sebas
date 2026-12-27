# spec-external-ok: M12.9-WP3 config.view_self 工具/工具面/审计验收，纯内存与临时 SQLite，不访问外部服务
require "spec"
require "json"
require "file_utils"
require "random/secure"
require "log"
require "../../src/tools/config_view_self_tool"
require "../../src/tools/executor"
require "../../src/tools/face"
require "../../src/tools/view_projection"
require "../../src/agents/self_config_view"
require "../../src/agents/identity_prompt"
require "../../src/agents/reception/reception"
require "../../src/orchestration/fork/capability"
require "../../src/platform/config/loader"
require "../../src/platform/store/store"
require "../../src/channels/registry"

M129_TOOL_ENV_SECRET_MARKER       = "m129-tool-env-secret-marker"
M129_TOOL_LITERAL_KEY_MARKER      = "m129-tool-literal-key-marker"
M129_TOOL_PRIVATE_KEY_MARKER      = "m129-tool-private-key-plaintext-marker"
M129_TOOL_HTTP_TOKEN_MARKER       = "m129-tool-http-token-marker"
M129_TOOL_CHANNEL_PASSWORD_MARKER = "m129-tool-channel-password-marker"
M129_TOOL_RELAY_HOST_MARKER       = "m129-tool-relay.invalid"
M129_TOOL_MAIN_MARKER             = "M129-TOOL-MAIN-MARKER"
M129_TOOL_OTHER_MARKER            = "M129-TOOL-OTHER-MARKER"
M129_TOOL_OTHER_CATEGORY_MARKER   = "m129-tool-other-category-marker"
M129_TOOL_OTHER_SKILL_MARKER      = "m129-tool-other-skill-marker"

private class M129ToolForkStub < Sebas::Tools::Tool
  def initialize
    super("fork", "m129 fork stub", Sebas::Tools::ReplaySemantics::Safe, Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    Sebas::Tools::ToolResult.success("stub")
  end
end

private def m129_tool_yaml : String
  <<-YAML
    providers:
      deepseek:
        base_url: https://#{M129_TOOL_RELAY_HOST_MARKER}/v1
        protocol: openai-compatible
        api_key: ${M129_TOOL_ENV_KEY}
      openai:
        base_url: https://m129-tool-openai.invalid/v1
        protocol: openai-compatible
        api_key: #{M129_TOOL_LITERAL_KEY_MARKER}-#{M129_TOOL_PRIVATE_KEY_MARKER}
    gateway:
      http:
        port: 0
        token: #{M129_TOOL_HTTP_TOKEN_MARKER}
      memory: { inject: { enabled: false } }
    agents:
      main:
        provider: deepseek
        model: deepseek-chat
        display_name: #{M129_TOOL_MAIN_MARKER}
        tools:
          allow: [session.read, config.view_self, memory.search]
        skills: [zeta, alpha]
      other:
        provider: openai
        model: openai/gpt-4o-mini
        display_name: #{M129_TOOL_OTHER_MARKER}
        category: #{M129_TOOL_OTHER_CATEGORY_MARKER}
        tools: { allow: [file.write] }
        skills: [#{M129_TOOL_OTHER_SKILL_MARKER}]
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: #{M129_TOOL_CHANNEL_PASSWORD_MARKER} }
    YAML
end

private def m129_tool_config : Sebas::Platform::Config::Config
  env = ->(key : String) : String? do
    key == "M129_TOOL_ENV_KEY" ? M129_TOOL_ENV_SECRET_MARKER : nil
  end
  Sebas::Platform::Config::Loader.from_content(m129_tool_yaml, env_lookup: env)
end

private def m129_tool_face(allow : Array(String),
                           front_desk : Bool = false) : Sebas::Tools::Face
  config = m129_tool_config
  Sebas::Tools::Face.build_with_allow(
    Sebas::Channels::Registry.new, nil, allow, front_desk,
    config: config, skills_root: nil,
    fork_registrar: ->(registry : Sebas::Tools::Registry) do
      registry.register(M129ToolForkStub.new)
      nil
    end)
end

private def m129_tool_skills : Array(Sebas::Agents::Skills::Skill)
  [
    Sebas::Agents::Skills::Skill.new("zeta", "zeta", "zeta body", "/m129/tool/zeta/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha", "alpha body", "/m129/tool/alpha/SKILL.md"),
  ]
end

private def m129_tool_store : Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-m129-tool-acc", Random::Secure.hex(5)]
  FileUtils.mkdir_p(dir)
  Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

private def m129_tool_ctx(session_key : String = "agent:main:acc:email:peer",
                          event_id : String = "evt-m129:r1",
                          store : Sebas::Platform::Store::Store? = nil,
                          ledger : Sebas::Tools::EffectsLedger? = nil) : Sebas::Tools::ToolContext
  Sebas::Tools::ToolContext.new(session_key, "acc", event_id, store || m129_tool_store, ledger: ledger)
end

private def m129_tool_bound(agent_id : String = "main",
                            calls : Array(String)? = nil) : Sebas::Tools::ConfigViewSelfTool
  config = m129_tool_config
  agent = config.agents[agent_id]
  resolution = Sebas::Agents::IdentityPrompt.resolution_for(config, agent)
  face = Sebas::Tools::Face.build_with_allow(
    Sebas::Channels::Registry.new, nil, agent.tools.try(&.allow) || ["*"], false,
    config: config, skills_root: nil)
  visible = agent_id == "main" ? m129_tool_skills : [] of Sebas::Agents::Skills::Skill
  tool = Sebas::Tools::ConfigViewSelfTool.new
  builder = -> do
    calls.try(&.push("called"))
    Sebas::Agents::SelfConfigView.project(
      config, agent_id,
      resolution: resolution, face: face, skills_visible: visible,
      provider_secret_status: "configured")
  end
  tool.bind_turn(agent_id, "turn:evt-m129", builder)
  tool
end

private def m129_tool_audit(&)
  backend = ::Log::MemoryBackend.new
  begin
    ::Log.builder.bind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
    yield
  ensure
    ::Log.builder.unbind("sebas.tools.config_view_self", ::Log::Severity::Info, backend)
  end
  backend.entries.dup
end

describe "M12.9-WP3 config.view_self 工具/工具面审计验收（#1166，E5–E7 复核）" do
  it "E5 只读工具元数据/默认注册/来源与无写入能力；registry 无 config.update_self" do
    tool = Sebas::Tools::ConfigViewSelfTool.new
    tool.name.should eq("config.view_self")
    tool.replay.should eq(Sebas::Tools::ReplaySemantics::Safe)
    tool.risk.should eq(Sebas::Tools::Risk::Low)
    tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    Sebas::Tools::Face.source_of("config.view_self").should eq(Sebas::Tools::Face::SOURCE_CONFIG)
    Sebas::Tools::Face::CONFIG_TOOLS.should eq(["config.view_self"])
    Sebas::Tools::ViewProjection.contract_source(Sebas::Tools::Face::SOURCE_CONFIG).should eq("builtin")

    registry = Sebas::Tools.default_registry(Sebas::Channels::Registry.new)
    registered = registry.find("config.view_self") || raise "missing config.view_self"
    registered.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    registry.find("config.update_self").should be_nil
    registry.names.should_not contain("config.update_self")
  end

  it "E5 输入闭集：仅可选 section 四分区；agent_id/path/raw/未知分区/类型错结构化拒绝且不调用投影器" do
    calls = [] of String
    tool = m129_tool_bound(calls: calls)
    ctx = m129_tool_ctx
    inputs = [
      %({"agent_id":"other"}),
      %({"path":"/tmp/config.yaml"}),
      %({"raw":true}),
      %({"section":"model","agent_id":"other"}),
      %({"section":"unknown"}),
      %({"section":""}),
      %({"section":7}),
      %({"section":null}),
      %({"section":"model","extra":true}),
      %([]),
    ]
    inputs.each do |json|
      result = tool.run(JSON.parse(json), ctx)
      result.ok?.should be_false
      result.code.should eq("invalid_args")
      result.category.should eq(Sebas::Tools::ErrorCategory::Permanent)
      result.output.should be_empty
      result.error.to_s.should_not contain(M129_TOOL_OTHER_MARKER)
    end
    calls.should be_empty
  end

  it "E5 默认摘要/四分区选择/自身身份隔离；未绑定与跨 agent 拒绝" do
    tool = m129_tool_bound
    ctx = m129_tool_ctx
    full = JSON.parse(tool.run(JSON.parse("{}"), ctx).output)
    full["schema_version"].as_i.should eq(1)
    full["agent_id"].as_s.should eq("main")
    full.as_h.keys.sort!.should eq(["agent_id", "limits", "model", "schema_version", "skills", "tools"])
    full["tools"]["effective"].as_a.map(&.as_s).should contain("config.view_self")
    full["model"]["api_key"]["status"].as_s.should eq("configured")

    %w[model limits tools skills].each do |section|
      result = tool.run(JSON.parse({"section" => section}.to_json), ctx)
      result.ok?.should be_true
      payload = JSON.parse(result.output)
      payload.as_h.keys.sort!.should eq(["agent_id", "schema_version", section].sort!)
      payload.as_h.has_key?("section").should be_false
    end

    other = m129_tool_bound("other")
    other_result = other.run(JSON.parse("{}"), m129_tool_ctx("agent:other:acc:email:peer"))
    other_result.ok?.should be_true
    other_json = JSON.parse(other_result.output)
    other_json["agent_id"].as_s.should eq("other")
    other_json["model"]["provider"].as_s.should eq("openai")
    other_result.output.should_not contain(M129_TOOL_MAIN_MARKER)
    other_result.output.should_not contain("deepseek-chat")

    unbound = Sebas::Tools::ConfigViewSelfTool.new
    unbound.run(JSON.parse("{}"), ctx).code.should eq("context_unavailable")
    mismatch = tool.run(JSON.parse(%({"section":"model"})), m129_tool_ctx("agent:other:acc:email:peer"))
    mismatch.ok?.should be_false
    mismatch.code.should eq("scope_denied")
    mismatch.output.should be_empty
  end

  it "E5/E3 工具输出脱敏 No-Go 负例：无秘密/环境值/base_url/raw YAML/其他 agent/运维字段" do
    tool = m129_tool_bound
    result = tool.run(JSON.parse("{}"), m129_tool_ctx)
    result.ok?.should be_true
    raw = result.output
    [
      M129_TOOL_ENV_SECRET_MARKER,
      M129_TOOL_LITERAL_KEY_MARKER,
      M129_TOOL_PRIVATE_KEY_MARKER,
      M129_TOOL_HTTP_TOKEN_MARKER,
      M129_TOOL_CHANNEL_PASSWORD_MARKER,
      M129_TOOL_RELAY_HOST_MARKER,
      M129_TOOL_MAIN_MARKER,
      M129_TOOL_OTHER_MARKER,
      M129_TOOL_OTHER_CATEGORY_MARKER,
      M129_TOOL_OTHER_SKILL_MARKER,
      "https://",
      "base_url",
      "providers:",
      "gateway:",
      "credentials:",
    ].each { |marker| raw.should_not contain(marker) }
    raw.should contain("\"status\":\"configured\"")

    ledger = Sebas::Tools::EffectsLedger.new
    registry = Sebas::Tools::Registry.new
    registry.register(tool)
    executor = Sebas::Tools::Executor.new(registry, Sebas::Channels::Registry.new)
    ctx = m129_tool_ctx(ledger: ledger)
    executed = executor.run("config.view_self", JSON.parse("{}"), ctx)
    executed.ok?.should be_true
    ledger.entries.should be_empty
  end

  it "E6 tools.allow 裁剪正反例与排除原因；前台只读保留 config.view_self 且不授予写能力" do
    Sebas::Agents::Reception::READ_ONLY_TOOLS.should eq(["session.read", "config.view_self"])
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("file.write").should be_false
    Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("command.exec").should be_false
    Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY.should eq(["memory.search", "session.read"])
    Sebas::Orchestration::Fork::Capability::DEFAULT_READ_ONLY.includes?("config.view_self").should be_false

    default = m129_tool_face(["*"])
    default.names.should contain("config.view_self")
    default.effective.find("config.view_self").try(&.side_effect).should eq(Sebas::Tools::SideEffect::ReadOnly)

    pruned = m129_tool_face(["session.read"])
    pruned.names.should eq(["session.read"])
    pruned.excluded.map { |entry| {entry.name, entry.source, entry.reason} }
      .should contain({"config.view_self", "config", "tools.allow"})

    only = m129_tool_face(["config.view_self"])
    only.names.should eq(["config.view_self"])
    only.effective.find("file.write").should be_nil

    front = m129_tool_face(["*"], front_desk: true)
    front.names.should eq(["session.read", "config.view_self"])
    front.effective.names.each do |name|
      tool = front.effective.find(name) || raise "missing #{name}"
      tool.side_effect.should eq(Sebas::Tools::SideEffect::ReadOnly)
    end
    front.effective.find("file.write").should be_nil
    front.effective.find("message.send").should be_nil
    front.effective.find("command.exec").should be_nil
    front.excluded.map { |entry| {entry.name, entry.reason} }
      .should contain({"message.send", "front_desk_narrowed"})
    front.excluded.map { |entry| {entry.name, entry.reason} }
      .should contain({"file.write", "front_desk_narrowed"})

    front_pruned = m129_tool_face(["session.read"], front_desk: true)
    front_pruned.names.should eq(["session.read"])
    front_pruned.excluded.map { |entry| {entry.name, entry.reason} }
      .should contain({"config.view_self", "tools.allow"})

    front_writes = m129_tool_face(["config.view_self", "file.write", "command.exec"], front_desk: true)
    front_writes.names.should eq(["config.view_self"])
    front_writes.effective.find("file.write").should be_nil
    front_writes.effective.find("command.exec").should be_nil
  end

  it "E7 读调用审计样例：成功/分区/非法/跨身份均记 agent/session/turn/tool/section/status，不含视图/秘密" do
    tool = m129_tool_bound
    ctx = m129_tool_ctx
    entries = m129_tool_audit do
      tool.run(JSON.parse("{}"), ctx).ok?.should be_true
      tool.run(JSON.parse(%({"section":"tools"})), ctx).ok?.should be_true
      tool.run(JSON.parse(%({"section":"bogus"})), ctx).ok?.should be_false
      tool.run(JSON.parse(%({"agent_id":"other"})), ctx).ok?.should be_false
      tool.run(JSON.parse(%({"section":"model"})), m129_tool_ctx("agent:other:acc:email:peer")).code.should eq("scope_denied")
    end
    audit = entries.select(&.message.includes?("config.view_self audit agent="))
    audit.size.should eq(5)
    messages = audit.map(&.message)
    messages[0].should contain("agent=main")
    messages[0].should contain("session=agent:main:acc:email:peer")
    messages[0].should contain("turn=turn:evt-m129")
    messages[0].should contain("tool=config.view_self")
    messages[0].should contain("section=default")
    messages[0].should contain("status=ok")
    messages[1].should contain("section=tools")
    messages[1].should contain("status=ok")
    messages[2].should contain("section=invalid")
    messages[2].should contain("status=invalid_args")
    messages[3].should contain("status=invalid_args")
    messages[4].should contain("agent=main")
    messages[4].should contain("session=agent:other:acc:email:peer")
    messages[4].should contain("status=scope_denied")
    messages.each do |message|
      message.should_not contain("schema_version")
      message.should_not contain("deepseek-chat")
      message.should_not contain(M129_TOOL_ENV_SECRET_MARKER)
      message.should_not contain(M129_TOOL_LITERAL_KEY_MARKER)
      message.should_not contain(M129_TOOL_PRIVATE_KEY_MARKER)
      message.should_not contain(M129_TOOL_HTTP_TOKEN_MARKER)
      message.should_not contain(M129_TOOL_CHANNEL_PASSWORD_MARKER)
      message.should_not contain(M129_TOOL_RELAY_HOST_MARKER)
    end
  end
end
