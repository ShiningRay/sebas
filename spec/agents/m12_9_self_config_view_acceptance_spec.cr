# spec-external-ok: M12.9-WP3 自身配置视图验收（纯内存配置/假 vault/本地 Face），不访问外部服务
require "spec"
require "json"
require "../../src/agents/self_config_view"
require "../../src/agents/identity_prompt"
require "../../src/agents/provider_secret_status"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/platform/keys/vault"
require "../../src/tools/face"
require "../../src/tools/config_view_self_tool"
require "../../src/tools/view_projection"
require "../../src/channels/registry"

M129_ENV_SECRET_MARKER       = "m129-env-secret-value-marker"
M129_LITERAL_KEY_MARKER      = "m129-literal-provider-key-marker"
M129_VAULT_SECRET_MARKER     = "m129-vault-plaintext-marker"
M129_PRIVATE_KEY_MARKER      = "m129-private-key-plaintext-marker"
M129_HTTP_TOKEN_MARKER       = "m129-http-token-marker"
M129_CHANNEL_PASSWORD_MARKER = "m129-channel-password-marker"
M129_RELAY_HOST_MARKER       = "m129-relay.invalid"
M129_OPENAI_HOST_MARKER      = "m129-openai.invalid"
M129_MAIN_DISPLAY_MARKER     = "M129-MAIN-DISPLAY-MARKER"
M129_MAIN_CATEGORY_MARKER    = "m129-main-category-marker"
M129_MAIN_TAG_MARKER         = "m129-main-tag-marker"
M129_OTHER_DISPLAY_MARKER    = "M129-OTHER-DISPLAY-MARKER"
M129_OTHER_CATEGORY_MARKER   = "m129-other-category-marker"
M129_OTHER_SKILL_MARKER      = "m129-other-skill-marker"

class M129FakeVault < Sebas::Platform::Keys::Vault
  getter reads = [] of String

  def initialize(@entries = {} of String => String)
  end

  def set(channel_type : String, account_id : String, name : String, secret : String) : Nil
    @entries[namespaced_key(channel_type, account_id, name)] = secret
  end

  def get(channel_type : String, account_id : String, name : String) : String?
    key = namespaced_key(channel_type, account_id, name)
    @reads << key
    @entries[key]?
  end

  def delete(channel_type : String, account_id : String, name : String) : Nil
    @entries.delete(namespaced_key(channel_type, account_id, name))
  end
end

private def m129_view_yaml : String
  <<-YAML
    providers:
      deepseek:
        base_url: https://#{M129_RELAY_HOST_MARKER}/v1
        protocol: openai-compatible
        api_key: ${M129_ENV_API_KEY}
      openai:
        base_url: https://#{M129_OPENAI_HOST_MARKER}/v1
        protocol: openai-compatible
        api_key: #{M129_LITERAL_KEY_MARKER}-#{M129_PRIVATE_KEY_MARKER}
    gateway:
      http:
        port: 0
        token: #{M129_HTTP_TOKEN_MARKER}
      memory:
        inject: { enabled: false, soul: 3100 }
        consolidate: { window: 45 }
      compaction:
        idle: { min_tokens: 1700 }
        token:
          ratio: 0.72
          context_window: 18000
          models:
            deepseek-chat: { threshold_tokens: 13000 }
    agents:
      main:
        provider: deepseek
        model: deepseek-chat
        display_name: #{M129_MAIN_DISPLAY_MARKER}
        category: #{M129_MAIN_CATEGORY_MARKER}
        tags: [#{M129_MAIN_TAG_MARKER}]
        fallbacks:
          - { model: deepseek-reasoner }
          - { provider: openai, model: openai/gpt-4o-mini }
        retry: { max_attempts: 5 }
        memory:
          window: 80
          inject: { soul: 2600 }
          history: { max_lines: 1000 }
        compaction:
          idle: { min_tokens: 1200 }
          token: { ratio: 0.7 }
        tools:
          allow: [session.read, config.view_self, memory.search]
        skills: [zeta, alpha]
      other:
        provider: openai
        model: openai/gpt-4o-mini
        display_name: #{M129_OTHER_DISPLAY_MARKER}
        category: #{M129_OTHER_CATEGORY_MARKER}
        tools: { allow: [file.write] }
        skills: [#{M129_OTHER_SKILL_MARKER}]
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: #{M129_CHANNEL_PASSWORD_MARKER} }
    YAML
end

private def m129_view_config(model : String = "deepseek-chat") : Sebas::Platform::Config::Config
  env = ->(key : String) : String? do
    key == "M129_ENV_API_KEY" ? M129_ENV_SECRET_MARKER : nil
  end
  yaml = m129_view_yaml.sub("model: deepseek-chat", "model: #{model}")
  Sebas::Platform::Config::Loader.from_content(yaml, env_lookup: env)
end

private def m129_view_resolution(config : Sebas::Platform::Config::Config,
                                 agent_id : String = "main") : Sebas::Providers::Resolution
  Sebas::Agents::IdentityPrompt.resolution_for(config, config.agents[agent_id])
end

private def m129_view_face(config : Sebas::Platform::Config::Config,
                           agent_id : String = "main",
                           front_desk : Bool = false) : Sebas::Tools::Face
  agent = config.agents[agent_id]
  allow = agent.tools.try(&.allow) || ["*"]
  Sebas::Tools::Face.build_with_allow(
    Sebas::Channels::Registry.new, nil, allow, front_desk,
    config: config, skills_root: nil)
end

private def m129_view_skills : Array(Sebas::Agents::Skills::Skill)
  [
    Sebas::Agents::Skills::Skill.new("zeta", "zeta", "zeta body", "/m129/private/zeta/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha", "alpha body", "/m129/private/alpha/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha dup", "alpha body", "/m129/private/alpha/SKILL.md"),
  ]
end

private def m129_view_json(view : Hash(String, JSON::Any)) : JSON::Any
  JSON.parse(view.to_json)
end

private def m129_view_project(config : Sebas::Platform::Config::Config, agent_id : String = "main",
                              face : Sebas::Tools::Face? = nil,
                              skills_visible : Array(Sebas::Agents::Skills::Skill)? = m129_view_skills,
                              vault : Sebas::Platform::Keys::Vault? = nil,
                              resolution : Sebas::Providers::Resolution? = nil) : Hash(String, JSON::Any)
  res = resolution
  if res.nil? && config.agents[agent_id]?
    res = m129_view_resolution(config, agent_id)
  end
  secret_status = res ? Sebas::Agents::ProviderSecretStatus.status(vault, res.name) : nil
  Sebas::Agents::SelfConfigView.project(
    config, agent_id,
    resolution: res,
    face: face,
    skills_visible: skills_visible,
    provider_secret_status: secret_status)
end

describe "M12.9-WP3 配置自省投影器验收（#1166，E1–E4 复核与脱敏 No-Go 负例矩阵）" do
  it "E1 版本化/字段闭集/稳定排序/同输入同输出：schema_version=1 与固定顶层顺序" do
    config = m129_view_config
    face = m129_view_face(config)
    vault = M129FakeVault.new
    vault.set("provider", "deepseek", "api_key", M129_VAULT_SECRET_MARKER)
    first = m129_view_project(config, face: face, vault: vault)
    second = m129_view_project(config, face: face, vault: vault)

    first.to_json.should eq(second.to_json)
    raw = first.to_json
    raw.should start_with("{\"schema_version\":1,\"agent_id\":\"main\",\"model\":")
    raw.should contain("\"limits\":")
    raw.should contain("\"tools\":")
    raw.should contain("\"skills\":")
    raw.index!("\"model\":").should be < raw.index!("\"limits\":")
    raw.index!("\"limits\":").should be < raw.index!("\"tools\":")
    raw.index!("\"tools\":").should be < raw.index!("\"skills\":")

    payload = m129_view_json(first)
    payload["schema_version"].as_i.should eq(1)
    payload["agent_id"].as_s.should eq("main")
    payload.as_h.keys.sort!.should eq(["agent_id", "limits", "model", "schema_version", "skills", "tools"])
    payload["model"].as_h.keys.sort!.should eq(["api_key", "fallbacks", "model", "provider", "source", "sources"])
    payload["limits"].as_h.keys.sort!.should eq(["compaction", "memory", "retry", "source", "sources"])
    payload["tools"].as_h.keys.sort!.should eq(["allow", "effective", "excluded", "source", "sources"])
    payload["skills"].as_h.keys.sort!.should eq(["allowlist", "source", "sources", "visible"])

    effective = payload["tools"]["effective"].as_a.map(&.as_s)
    effective.should eq(effective.sort)
    excluded = payload["tools"]["excluded"].as_a.map { |item| {item["name"].as_s, item["reason"].as_s} }
    excluded.should eq(excluded.sort)
    payload["skills"]["visible"].as_a.map(&.as_s).should eq(["alpha", "zeta"])
    payload["model"]["fallbacks"].as_a.map(&.["model"].as_s).should eq(["deepseek-reasoner", "gpt-4o-mini"])
  end

  it "E2 来源层与未知/未装配字段：四分区 source/sources 标注；nil/未知 agent 显式 null 与 unavailable" do
    config = m129_view_config
    face = m129_view_face(config)
    vault = M129FakeVault.new
    vault.set("provider", "deepseek", "api_key", M129_VAULT_SECRET_MARKER)
    payload = m129_view_json(m129_view_project(config, face: face, vault: vault))

    payload["model"]["source"].as_s.should eq("agent")
    payload["model"]["sources"]["model"].as_s.should eq("agent")
    payload["model"]["sources"]["provider"].as_s.should eq("agent")
    payload["model"]["sources"]["fallbacks"].as_s.should eq("agent")
    payload["model"]["sources"]["api_key"].as_s.should eq("global")
    payload["limits"]["sources"]["memory.window"].as_s.should eq("agent")
    payload["limits"]["sources"]["memory.inject.enabled"].as_s.should eq("global")
    payload["limits"]["sources"]["memory.inject.memory"].as_s.should eq("default")
    payload["limits"]["sources"]["memory.consolidate.window"].as_s.should eq("global")
    payload["limits"]["sources"]["memory.history.max_lines"].as_s.should eq("agent")
    payload["tools"]["source"].as_s.should eq("agent")
    payload["tools"]["sources"]["allow"].as_s.should eq("agent")
    payload["tools"]["allow"]["raw"].as_a.map(&.as_s).should eq(["session.read", "config.view_self", "memory.search"])
    payload["skills"]["source"].as_s.should eq("agent")
    payload["skills"]["sources"]["allowlist"].as_s.should eq("agent")
    payload["skills"]["sources"]["visible"].as_s.should eq("agent")

    missing_agent = m129_view_json(m129_view_project(config, "nobody", face: nil, skills_visible: nil, vault: nil))
    missing_agent["agent_id"].as_s.should eq("nobody")
    %w[model limits tools skills].each do |section|
      missing_agent[section]["source"].as_s.should eq("unavailable")
      missing_agent[section]["sources"].as_h.values.each(&.as_s.should(eq("unavailable")))
    end
    missing_agent["model"]["model"].raw.should be_nil
    missing_agent["model"]["api_key"].raw.should be_nil
    missing_agent["limits"]["memory"].raw.should be_nil
    missing_agent["tools"]["effective"].raw.should be_nil
    missing_agent["tools"]["excluded"].raw.should be_nil
    missing_agent["skills"]["visible"].raw.should be_nil

    unresolved = m129_view_json(Sebas::Agents::SelfConfigView.project(
      config, "main", resolution: nil, face: nil, skills_visible: nil, provider_secret_status: nil))
    unresolved["model"]["model"].raw.should be_nil
    unresolved["model"]["source"].as_s.should eq("unavailable")
    unresolved["model"]["api_key"].raw.should be_nil
    unresolved["limits"]["memory"]["window"].as_i64.should eq(80_i64)
    unresolved["limits"]["source"].as_s.should eq("agent")
    unresolved["tools"]["effective"].raw.should be_nil
    unresolved["tools"]["excluded"].raw.should be_nil
    unresolved["skills"]["visible"].raw.should be_nil
  end

  it "E3 脱敏负例矩阵：API key/环境值/vault 明文/base_url/raw YAML/其他 agent 与运维字段不出现" do
    config = m129_view_config
    face = m129_view_face(config)
    vault = M129FakeVault.new
    vault.set("provider", "deepseek", "api_key", M129_VAULT_SECRET_MARKER)
    raw = m129_view_project(config, face: face, vault: vault).to_json

    [
      M129_ENV_SECRET_MARKER,
      M129_LITERAL_KEY_MARKER,
      M129_VAULT_SECRET_MARKER,
      M129_PRIVATE_KEY_MARKER,
      M129_HTTP_TOKEN_MARKER,
      M129_CHANNEL_PASSWORD_MARKER,
      M129_RELAY_HOST_MARKER,
      M129_OPENAI_HOST_MARKER,
      M129_MAIN_DISPLAY_MARKER,
      M129_MAIN_CATEGORY_MARKER,
      M129_MAIN_TAG_MARKER,
      M129_OTHER_DISPLAY_MARKER,
      M129_OTHER_CATEGORY_MARKER,
      M129_OTHER_SKILL_MARKER,
      "https://",
      "base_url",
      "providers:",
      "providers\"",
      "gateway:",
      "credentials:",
    ].each do |marker|
      raw.should_not contain(marker)
    end

    payload = m129_view_json(m129_view_project(config, face: face, vault: vault))
    payload["agent_id"].as_s.should eq("main")
    payload["model"]["api_key"]["status"].as_s.should eq("configured")
    payload["model"]["api_key"].as_h.keys.sort!.should eq(["status"])
    payload["skills"]["allowlist"].as_a.map(&.as_s).should eq(["zeta", "alpha"])
    payload["skills"]["visible"].as_a.map(&.as_s).should eq(["alpha", "zeta"])
    payload["tools"]["effective"].as_a.map(&.as_s).should_not contain("file.write")
    payload["tools"]["effective"].as_a.map(&.as_s).should_not contain("config.update_self")

    missing_vault = m129_view_json(m129_view_project(config, face: face, vault: M129FakeVault.new))
    missing_vault["model"]["api_key"]["status"].as_s.should eq("missing")
  end

  it "E4 复用既有口径：Face/ViewProjection 生效面与排除原因同源、密钥状态与共享判定同源" do
    config = m129_view_config
    face = m129_view_face(config)
    vault = M129FakeVault.new
    vault.set("provider", "deepseek", "api_key", M129_VAULT_SECRET_MARKER)
    payload = m129_view_json(m129_view_project(config, face: face, vault: vault))

    payload["tools"]["effective"].as_a.map(&.as_s).should eq(face.names.sort)
    payload["tools"]["excluded"].as_a.should eq(
      Sebas::Tools::ViewProjection.excluded_payload(face).sort_by { |item| {item["name"].as_s, item["reason"].as_s} })
    payload["tools"]["allow"].should eq(JSON.parse(Sebas::Tools::ViewProjection.allow_payload(["session.read", "config.view_self", "memory.search"]).to_json))
    payload["model"]["api_key"]["status"].as_s.should eq(
      Sebas::Agents::ProviderSecretStatus.status(vault, "deepseek"))
    payload["tools"]["excluded"].as_a.each do |item|
      Sebas::Tools::Face::REASONS.should contain(item["reason"].as_s)
      ["builtin", "skills", "assembly", "web", "dialog_fork", "plugin", "mcp"].should contain(item["source"].as_s)
    end
  end

  it "E8 投影器只读传给它的快照：Config::CURRENT 变化不污染同输入投影（纯函数）" do
    config_v1 = m129_view_config
    config_v2 = m129_view_config("deepseek-v2")
    face_v1 = m129_view_face(config_v1)
    resolution_v1 = m129_view_resolution(config_v1)
    expected = Sebas::Agents::SelfConfigView.project(
      config_v1, "main", resolution: resolution_v1, face: face_v1,
      skills_visible: m129_view_skills)
    previous = Sebas::Platform::Config::CURRENT.get
    begin
      Sebas::Platform::Config::CURRENT.set(config_v2)
      after = Sebas::Agents::SelfConfigView.project(
        config_v1, "main", resolution: resolution_v1, face: face_v1,
        skills_visible: m129_view_skills)
      after.to_json.should eq(expected.to_json)
      after["model"]["model"].as_s.should eq("deepseek-chat")
      Sebas::Agents::SelfConfigView.project(
        config_v2, "main", resolution: m129_view_resolution(config_v2),
        face: m129_view_face(config_v2), skills_visible: m129_view_skills)["model"]["model"].as_s.should eq("deepseek-v2")
    ensure
      Sebas::Platform::Config::CURRENT.set(previous)
    end
  end
end
