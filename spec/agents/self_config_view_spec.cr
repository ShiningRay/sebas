# spec-external-ok: 自身生效配置视图纯投影器用例，纯内存配置/假 vault/本地 Face，不访问外部服务
require "spec"
require "json"
require "../../src/agents/self_config_view"
require "../../src/platform/config/loader"
require "../../src/providers/providers"
require "../../src/tools/face"
require "../../src/channels/registry"
require "../../src/platform/keys/vault"
require "../../src/admin/service/providers_view"
require "../../src/admin/service/tools_view"

private class SelfConfigFakeVault < Sebas::Platform::Keys::Vault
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

private def self_config_yaml : String
  <<-YAML
    providers:
      deepseek:
        base_url: https://relay.secret.example/v1
        protocol: openai-compatible
        api_key: ${SELF_VIEW_TEST_KEY}
      openai:
        base_url: https://openai.relay.secret.example/v1
        protocol: openai-compatible
        api_key: sk-literal-secret-1164
    gateway:
      memory:
        inject: { enabled: false, soul: 3000 }
        consolidate: { window: 40 }
      compaction:
        idle: { min_tokens: 1500 }
        token:
          ratio: 0.75
          context_window: 16000
          models:
            deepseek-chat: { threshold_tokens: 12000 }
    agents:
      main:
        provider: deepseek
        model: deepseek-chat
        display_name: Main Agent
        fallbacks:
          - { model: deepseek-reasoner }
          - { provider: openai, model: openai/gpt-4o-mini }
        retry: { max_attempts: 5 }
        memory:
          window: 80
          inject: { soul: 2500 }
          history: { max_lines: 1000 }
        compaction:
          idle: { min_tokens: 1200 }
          token: { ratio: 0.7 }
        tools:
          allow: [session.read, memory.search]
        skills: [zeta, alpha]
      other:
        provider: openai
        model: openai/gpt-4o-mini
        display_name: Other Agent
        category: other-agent-category
        tools: { allow: [file.write] }
        skills: [secret-skill]
    YAML
end

private def self_config_load : Sebas::Platform::Config::Config
  env = ->(key : String) : String? { key == "SELF_VIEW_TEST_KEY" ? "env-secret-value-1164" : nil }
  Sebas::Platform::Config::Loader.from_content(self_config_yaml, env_lookup: env)
end

private def self_config_resolution(config : Sebas::Platform::Config::Config,
                                   agent : Sebas::Platform::Config::AgentConfig) : Sebas::Providers::Resolution
  name = agent.provider || agent.provider_ref || agent.model.split("/").first?
  name = name.try { |item| item.strip.empty? ? nil : item.strip }
  pcfg = name.try { |item| config.providers[item]? }
  cfg = pcfg.try do |entry|
    Sebas::Providers::ProviderCfg.new(entry.api_key, entry.base_url, entry.protocol, entry.allow_insecure_http?)
  end
  spec = name.try { |item| Sebas::Providers.spec_for(item) }
  Sebas::Providers.resolve(agent.provider, agent.provider_ref, agent.model, cfg, spec, nil, nil)
end

private def self_config_face(config : Sebas::Platform::Config::Config,
                             agent : Sebas::Platform::Config::AgentConfig) : Sebas::Tools::Face
  allow = agent.tools.try(&.allow) || ["*"]
  Sebas::Tools::Face.build_with_allow(
    Sebas::Channels::Registry.new, nil, allow, false, config: config, skills_root: nil)
end

private def self_config_skills : Array(Sebas::Agents::Skills::Skill)
  [
    Sebas::Agents::Skills::Skill.new("zeta", "zeta skill", "zeta body", "/secret/zeta/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha skill", "alpha body", "/secret/alpha/SKILL.md"),
    Sebas::Agents::Skills::Skill.new("alpha", "alpha dup", "alpha body", "/secret/alpha/SKILL.md"),
  ]
end

private def self_config_view_json(view : Hash(String, JSON::Any)) : JSON::Any
  JSON.parse(view.to_json)
end

module Sebas
  describe "自身生效配置视图投影器 SelfConfigView（M12.9-WP1 #1164，契约 agent-config-self-view.md §4、§8 E1–E4）" do
    it "E1 纯函数与版本化结构：schema_version/agent_id、四分区闭集、固定顺序、稳定排序、同输入同输出" do
      config = self_config_load
      agent = config.agents["main"]
      resolution = self_config_resolution(config, agent)
      face = self_config_face(config, agent)
      skills = self_config_skills
      view = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "configured")
      payload = self_config_view_json(view)

      view.keys.should eq(["schema_version", "agent_id", "model", "limits", "tools", "skills"])
      payload["schema_version"].as_i64.should eq(1_i64)
      payload["agent_id"].as_s.should eq("main")
      payload["model"].as_h.keys.should eq(["source", "sources", "model", "provider", "fallbacks", "api_key"])
      payload["limits"].as_h.keys.should eq(["source", "sources", "memory", "compaction", "retry"])
      payload["tools"].as_h.keys.should eq(["source", "sources", "allow", "effective", "excluded"])
      payload["skills"].as_h.keys.should eq(["source", "sources", "allowlist", "visible"])

      payload["model"]["model"].as_s.should eq("deepseek-chat")
      payload["model"]["provider"].as_s.should eq("deepseek")
      fallbacks = payload["model"]["fallbacks"].as_a
      fallbacks.size.should eq(2)
      fallbacks[0]["provider"].as_s.should eq("deepseek")
      fallbacks[0]["model"].as_s.should eq("deepseek-reasoner")
      fallbacks[1]["provider"].as_s.should eq("openai")
      fallbacks[1]["model"].as_s.should eq("gpt-4o-mini")
      payload["model"]["api_key"]["status"].as_s.should eq("configured")

      payload["limits"]["memory"]["window"].as_i64.should eq(80_i64)
      payload["limits"]["memory"]["inject"]["enabled"].as_bool.should be_false
      payload["limits"]["memory"]["inject"]["soul"].as_i64.should eq(2500_i64)
      payload["limits"]["memory"]["inject"]["memory"].as_i64.should eq(2000_i64)
      payload["limits"]["memory"]["consolidate"]["window"].as_i64.should eq(40_i64)
      payload["limits"]["memory"]["history"]["max_lines"].as_i64.should eq(1000_i64)
      payload["limits"]["compaction"]["min_tokens"].as_i64.should eq(1200_i64)
      payload["limits"]["compaction"]["token"]["ratio"].as_f.should eq(0.7)
      payload["limits"]["compaction"]["token"]["context_window"].as_i64.should eq(16000_i64)
      payload["limits"]["compaction"]["token"]["threshold_tokens"].as_i64.should eq(12000_i64)
      payload["limits"]["retry"]["max_attempts"].as_i64.should eq(5_i64)

      payload["tools"]["allow"]["raw"].as_a.map(&.as_s).should eq(["session.read", "memory.search"])
      payload["tools"]["allow"]["normalized"].as_a.map(&.as_s).should eq(["session.read", "memory.search"])
      effective = payload["tools"]["effective"].as_a.map(&.as_s)
      effective.should eq(["memory.search", "session.read"])
      excluded = payload["tools"]["excluded"].as_a
      excluded.should_not be_empty
      excluded_names = excluded.map(&.["name"].as_s)
      excluded_names.should eq(excluded_names.sort)
      excluded.each do |item|
        Tools::Face::REASONS.should contain(item["reason"].as_s)
        %w[builtin skills assembly web dialog_fork plugin].should contain(item["source"].as_s)
      end

      payload["skills"]["allowlist"].as_a.map(&.as_s).should eq(["zeta", "alpha"])
      payload["skills"]["visible"].as_a.map(&.as_s).should eq(["alpha", "zeta"])

      again = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "configured")
      again.to_json.should eq(view.to_json)
    end

    it "E2 四分区来源层标注与未知/未装配字段显式 null/unavailable，不静默省略" do
      config = self_config_load
      agent = config.agents["main"]
      resolution = self_config_resolution(config, agent)
      face = self_config_face(config, agent)
      skills = self_config_skills
      view = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "missing")
      payload = self_config_view_json(view)

      payload["model"]["source"].as_s.should eq("agent")
      payload["model"]["sources"]["model"].as_s.should eq("agent")
      payload["model"]["sources"]["provider"].as_s.should eq("agent")
      payload["model"]["sources"]["fallbacks"].as_s.should eq("agent")
      payload["model"]["sources"]["api_key"].as_s.should eq("global")
      payload["model"]["api_key"]["status"].as_s.should eq("missing")

      limits_sources = payload["limits"]["sources"]
      limits_sources["memory.window"].as_s.should eq("agent")
      limits_sources["memory.inject.enabled"].as_s.should eq("global")
      limits_sources["memory.inject.soul"].as_s.should eq("agent")
      limits_sources["memory.inject.memory"].as_s.should eq("default")
      limits_sources["memory.consolidate.window"].as_s.should eq("global")
      limits_sources["memory.history.max_lines"].as_s.should eq("agent")
      limits_sources["compaction.enabled"].as_s.should eq("default")
      limits_sources["compaction.min_tokens"].as_s.should eq("agent")
      limits_sources["compaction.token.ratio"].as_s.should eq("agent")
      limits_sources["compaction.token.context_window"].as_s.should eq("global")
      limits_sources["compaction.token.threshold_tokens"].as_s.should eq("global")
      limits_sources["retry.max_attempts"].as_s.should eq("agent")
      limits_sources["retry.initial_delay_ms"].as_s.should eq("default")
      payload["limits"]["source"].as_s.should eq("agent")

      payload["tools"]["source"].as_s.should eq("agent")
      payload["tools"]["sources"]["allow"].as_s.should eq("agent")
      payload["tools"]["sources"]["effective"].as_s.should eq("agent")
      payload["tools"]["sources"]["excluded"].as_s.should eq("agent")
      payload["skills"]["source"].as_s.should eq("agent")
      payload["skills"]["sources"]["allowlist"].as_s.should eq("agent")
      payload["skills"]["sources"]["visible"].as_s.should eq("agent")

      partial = self_config_view_json(Agents::SelfConfigView.project(config, "main"))
      partial["model"]["source"].as_s.should eq("unavailable")
      partial["model"]["model"].raw.should be_nil
      partial["model"]["provider"].raw.should be_nil
      partial["model"]["fallbacks"].raw.should be_nil
      partial["model"]["api_key"].raw.should be_nil
      partial["model"]["sources"].as_h.values.each(&.as_s.should(eq("unavailable")))
      partial["model"].as_h.keys.should eq(payload["model"].as_h.keys)

      partial["tools"]["allow"]["raw"].as_a.map(&.as_s).should eq(["session.read", "memory.search"])
      partial["tools"]["effective"].raw.should be_nil
      partial["tools"]["excluded"].raw.should be_nil
      partial["tools"]["sources"]["allow"].as_s.should eq("agent")
      partial["tools"]["sources"]["effective"].as_s.should eq("unavailable")
      partial["tools"]["sources"]["excluded"].as_s.should eq("unavailable")
      partial["tools"].as_h.keys.should eq(payload["tools"].as_h.keys)

      partial["skills"]["allowlist"].as_a.map(&.as_s).should eq(["zeta", "alpha"])
      partial["skills"]["visible"].raw.should be_nil
      partial["skills"]["sources"]["allowlist"].as_s.should eq("agent")
      partial["skills"]["sources"]["visible"].as_s.should eq("unavailable")
      partial["skills"].as_h.keys.should eq(payload["skills"].as_h.keys)

      partial["limits"]["memory"]["window"].as_i64.should eq(80_i64)
      partial["limits"].as_h.keys.should eq(payload["limits"].as_h.keys)

      missing = self_config_view_json(Agents::SelfConfigView.project(config, "nobody",
        resolution: resolution, face: face, skills_visible: skills, provider_secret_status: "configured"))
      missing["schema_version"].as_i64.should eq(1_i64)
      missing["agent_id"].as_s.should eq("nobody")
      missing["model"]["source"].as_s.should eq("unavailable")
      missing["limits"]["source"].as_s.should eq("unavailable")
      missing["tools"]["source"].as_s.should eq("unavailable")
      missing["skills"]["source"].as_s.should eq("unavailable")
      %w[model limits tools skills].each do |section|
        missing[section]["sources"].as_h.values.each(&.as_s.should(eq("unavailable")))
      end
      missing["model"]["model"].raw.should be_nil
      missing["limits"]["memory"].raw.should be_nil
      missing["tools"]["allow"].raw.should be_nil
      missing["skills"]["visible"].raw.should be_nil
      missing["model"].as_h.keys.should eq(payload["model"].as_h.keys)
      missing["limits"].as_h.keys.should eq(payload["limits"].as_h.keys)
      missing["tools"].as_h.keys.should eq(payload["tools"].as_h.keys)
      missing["skills"].as_h.keys.should eq(payload["skills"].as_h.keys)
      missing.to_json.should_not contain("deepseek")
      missing.to_json.should_not contain("Main Agent")
      missing.to_json.should_not contain("Other Agent")
    end

    it "E3 脱敏正负样例：无原始 YAML/env 值/API key/base_url/其他 agent/运维字段，密钥只报 configured|missing" do
      config = self_config_load
      agent = config.agents["main"]
      resolution = self_config_resolution(config, agent)
      face = self_config_face(config, agent)
      skills = self_config_skills

      configured = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "configured")
      configured_json = configured.to_json
      configured_json.should contain("\"status\":\"configured\"")
      configured_json.should_not contain("env-secret-value-1164")
      configured_json.should_not contain("sk-literal-secret-1164")
      configured_json.should_not contain("https://")
      configured_json.should_not contain("relay.secret.example")
      configured_json.should_not contain("api.deepseek.com")
      configured_json.should_not contain("agents/other")
      configured_json.should_not contain("SOUL.md")
      configured_json.should_not contain("persona_file")
      configured_json.should_not contain("secret-skill")
      configured_json.should_not contain("Other Agent")
      configured_json.should_not contain("other")
      configured_json.should_not contain("providers:")
      configured_json.should_not contain("api_key:")
      configured_json.should_not contain("${")
      configured_json.should_not contain("sk-")
      configured_json.should_not contain("base_url")
      configured_json.should_not contain("connection")
      configured_json.should_not contain("vault")

      missing = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "missing")
      missing.to_json.should contain("\"status\":\"missing\"")
      missing.to_json.should_not contain("env-secret-value-1164")
      fallback_nil = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills)
      fallback_nil.to_json.should contain("\"status\":\"missing\"")
      invalid = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: "leaked-secret-status")
      invalid.to_json.should contain("\"status\":\"missing\"")
      invalid.to_json.should_not contain("leaked-secret-status")
    end

    it "E2 默认层与推断 provider：无 agent 覆盖时四分区来源层均标 default" do
      config = Platform::Config::Config.from_yaml("agents:\n  main:\n    model: deepseek/deepseek-chat\n")
      agent = config.agents["main"]
      resolution = Providers.resolve(nil, nil, "deepseek/deepseek-chat", nil,
        Providers.spec_for("deepseek"), nil, nil)
      face = self_config_face(config, agent)
      view = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: [] of Agents::Skills::Skill,
        provider_secret_status: "missing")
      payload = self_config_view_json(view)

      payload["model"]["model"].as_s.should eq("deepseek-chat")
      payload["model"]["provider"].as_s.should eq("deepseek")
      payload["model"]["sources"]["model"].as_s.should eq("agent")
      payload["model"]["sources"]["provider"].as_s.should eq("default")
      payload["model"]["sources"]["fallbacks"].as_s.should eq("default")
      payload["model"]["sources"]["api_key"].as_s.should eq("default")
      payload["model"]["fallbacks"].as_a.should be_empty
      payload["model"]["api_key"]["status"].as_s.should eq("missing")

      payload["limits"]["source"].as_s.should eq("default")
      payload["limits"]["sources"].as_h.values.each(&.as_s.should(eq("default")))
      payload["tools"]["source"].as_s.should eq("default")
      payload["tools"]["allow"]["raw"].as_a.map(&.as_s).should eq(["*"])
      payload["tools"]["allow"]["normalized"].as_s.should eq("*")
      payload["tools"]["sources"].as_h.values.each(&.as_s.should(eq("default")))
      payload["skills"]["source"].as_s.should eq("default")
      payload["skills"]["allowlist"].raw.should be_nil
      payload["skills"]["visible"].as_a.should be_empty
      payload["skills"]["sources"].as_h.values.each(&.as_s.should(eq("default")))
    end

    it "E4 复用 ProvidersView/ToolsView/Face 口径：密钥状态与工具生效面/排除原因与旧视图一致" do
      config = self_config_load
      agent = config.agents["main"]
      resolution = self_config_resolution(config, agent)
      face = self_config_face(config, agent)
      skills = self_config_skills
      vault = SelfConfigFakeVault.new({"provider/deepseek/api_key" => "sk-vault-secret-1164"})

      providers_view = Admin::Service::ProvidersView.new(-> { config.providers }, vault)
      providers_result = providers_view.list({} of String => JSON::Any)
      providers_payload = JSON::Any.new(providers_result.payload || raise "providers.list payload missing")
      provider_entry = providers_payload["providers"].as_a.find { |item| item["name"].as_s == "deepseek" } ||
                       raise "deepseek entry missing"
      provider_entry["api_key"]["status"].as_s.should eq("configured")

      view = Agents::SelfConfigView.project(config, "main",
        resolution: resolution, face: face, skills_visible: skills,
        provider_secret_status: Agents::ProviderSecretStatus.status(vault, resolution.name))
      payload = self_config_view_json(view)
      payload["model"]["api_key"]["status"].as_s.should eq(provider_entry["api_key"]["status"].as_s)
      payload["model"]["api_key"].as_h.keys.should eq(["status"])
      payload.to_json.should_not contain("sk-vault-secret-1164")
      payload.to_json.should_not contain(provider_entry["base_url"].as_s)

      tools_view = Admin::Service::ToolsView.new(
        Channels::Registry.new, nil, config_provider: -> { config })
      tools_result = tools_view.list({"agent" => JSON::Any.new("main")})
      tools_payload = JSON::Any.new(tools_result.payload || raise "tools.list payload missing")
      tools_included = tools_payload["tools"].as_a
        .select(&.["included"].as_bool)
        .map(&.["name"].as_s)
      tools_included.sort!
      tools_excluded = tools_payload["excluded"].as_a.map do |item|
        {"name" => item["name"].as_s, "source" => item["source"].as_s, "reason" => item["reason"].as_s}
      end

      payload["tools"]["effective"].as_a.map(&.as_s).should eq(tools_included)
      view_excluded = payload["tools"]["excluded"].as_a.map do |item|
        {"name" => item["name"].as_s, "source" => item["source"].as_s, "reason" => item["reason"].as_s}
      end
      view_excluded.should eq(tools_excluded)
      payload["tools"]["allow"]["raw"].should eq(tools_payload["allow"]["raw"])
      payload["tools"]["allow"]["normalized"].should eq(tools_payload["allow"]["normalized"])

      # 与 turn 期 Face.build 同源：生效集合逐名一致。
      payload["tools"]["effective"].as_a.map(&.as_s).should eq(face.names.sort)
      face.names.sort.should eq(tools_included)
    end
  end
end
