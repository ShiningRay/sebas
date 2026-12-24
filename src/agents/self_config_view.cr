# frozen_string_literal: true

require "json"
require "../platform/config/schema"
require "../providers/providers"
require "../tools/face"
require "../tools/view_projection"
require "./skills/skills"
require "./memory/settings"
require "../sessions/compaction/settings"
require "./provider_secret_status"

# 自身生效配置视图纯投影器（M12.9-WP1 #1164，契约 agent-config-self-view.md §4）：
#
# 输入是 turn 开始时的配置快照与已解析的运行态（provider/model Resolution、生效
# Tools::Face、当前可见技能）；不读文件、不读 ENV、不返回 raw 文档。输出 JSON 友好、
# 稳定排序、顶层带 `schema_version`（当前 1）与自身 `agent_id`；四分区闭集
# model / limits / tools / skills，各分区带来源层（default / global / agent）与逐字段
# sources；未知或未装配字段显式 null + sources=unavailable，不静默省略。
#
# 脱敏边界：只输出允许字段，不返回原始 YAML/整份配置、环境值、api_key/token/密码/
# 私钥/vault 明文、provider base_url/连接串、其他 agent 或运维面字段。密钥只报
# configured|missing，判定与 ProvidersView 共用 ProviderSecretStatus；工具面与
# ToolsView 共用 Tools::ViewProjection/Face 差集口径。
module Sebas
  module Agents
    class SelfConfigView
      SCHEMA_VERSION = 1
      SECTIONS       = ["model", "limits", "tools", "skills"]

      SOURCE_DEFAULT     = "default"
      SOURCE_GLOBAL      = "global"
      SOURCE_AGENT       = "agent"
      SOURCE_UNAVAILABLE = "unavailable"

      MODEL_SOURCE_KEYS = ["model", "provider", "fallbacks", "api_key"]
      TOOLS_SOURCE_KEYS = ["allow", "effective", "excluded"]
      SKILL_SOURCE_KEYS = ["allowlist", "visible"]
      LIMIT_SOURCE_KEYS = [
        "memory.window",
        "memory.inject.enabled",
        "memory.inject.soul",
        "memory.inject.memory",
        "memory.inject.user",
        "memory.consolidate.enabled",
        "memory.consolidate.window",
        "memory.consolidate.idle_after_seconds",
        "memory.history.max_lines",
        "memory.history.entry_chars",
        "compaction.enabled",
        "compaction.idle_after_seconds",
        "compaction.min_tokens",
        "compaction.prefix_segments",
        "compaction.token.enabled",
        "compaction.token.ratio",
        "compaction.token.context_window",
        "compaction.token.threshold_tokens",
        "retry.max_attempts",
        "retry.initial_delay_ms",
        "retry.max_delay_ms",
      ]

      record Input,
        config : ::Sebas::Platform::Config::Config,
        agent_id : String,
        resolution : ::Sebas::Providers::Resolution? = nil,
        face : ::Sebas::Tools::Face? = nil,
        skills_visible : Array(::Sebas::Agents::Skills::Skill)? = nil,
        provider_secret_status : String? = nil

      def self.project(input : Input) : Hash(String, JSON::Any)
        agent = input.config.agents[input.agent_id]?
        return unavailable_view(input.agent_id) if agent.nil?

        {
          "schema_version" => JSON::Any.new(SCHEMA_VERSION.to_i64),
          "agent_id"       => JSON::Any.new(input.agent_id),
          "model"          => JSON::Any.new(model_section(input, agent)),
          "limits"         => JSON::Any.new(limits_section(input.config, input.agent_id, agent)),
          "tools"          => JSON::Any.new(tools_section(agent, input.face)),
          "skills"         => JSON::Any.new(skills_section(agent, input.skills_visible)),
        } of String => JSON::Any
      end

      def self.project(config : ::Sebas::Platform::Config::Config, agent_id : String, *,
                       resolution : ::Sebas::Providers::Resolution? = nil,
                       face : ::Sebas::Tools::Face? = nil,
                       skills_visible : Array(::Sebas::Agents::Skills::Skill)? = nil,
                       provider_secret_status : String? = nil) : Hash(String, JSON::Any)
        project(Input.new(config, agent_id, resolution, face, skills_visible, provider_secret_status))
      end

      private def self.unavailable_view(agent_id : String) : Hash(String, JSON::Any)
        {
          "schema_version" => JSON::Any.new(SCHEMA_VERSION.to_i64),
          "agent_id"       => JSON::Any.new(agent_id),
          "model"          => JSON::Any.new({
            "source"    => JSON::Any.new(SOURCE_UNAVAILABLE),
            "sources"   => unavailable_sources(MODEL_SOURCE_KEYS),
            "model"     => JSON::Any.new(nil),
            "provider"  => JSON::Any.new(nil),
            "fallbacks" => JSON::Any.new(nil),
            "api_key"   => JSON::Any.new(nil),
          } of String => JSON::Any),
          "limits" => JSON::Any.new({
            "source"     => JSON::Any.new(SOURCE_UNAVAILABLE),
            "sources"    => unavailable_sources(LIMIT_SOURCE_KEYS),
            "memory"     => JSON::Any.new(nil),
            "compaction" => JSON::Any.new(nil),
            "retry"      => JSON::Any.new(nil),
          } of String => JSON::Any),
          "tools" => JSON::Any.new({
            "source"    => JSON::Any.new(SOURCE_UNAVAILABLE),
            "sources"   => unavailable_sources(TOOLS_SOURCE_KEYS),
            "allow"     => JSON::Any.new(nil),
            "effective" => JSON::Any.new(nil),
            "excluded"  => JSON::Any.new(nil),
          } of String => JSON::Any),
          "skills" => JSON::Any.new({
            "source"    => JSON::Any.new(SOURCE_UNAVAILABLE),
            "sources"   => unavailable_sources(SKILL_SOURCE_KEYS),
            "allowlist" => JSON::Any.new(nil),
            "visible"   => JSON::Any.new(nil),
          } of String => JSON::Any),
        } of String => JSON::Any
      end

      private def self.model_section(input : Input, agent : ::Sebas::Platform::Config::AgentConfig) : Hash(String, JSON::Any)
        resolution = input.resolution
        unless resolution
          return {
            "source"    => JSON::Any.new(SOURCE_UNAVAILABLE),
            "sources"   => unavailable_sources(MODEL_SOURCE_KEYS),
            "model"     => JSON::Any.new(nil),
            "provider"  => JSON::Any.new(nil),
            "fallbacks" => JSON::Any.new(nil),
            "api_key"   => JSON::Any.new(nil),
          } of String => JSON::Any
        end

        fallbacks = agent.fallbacks.map do |fallback|
          provider = fallback.provider || resolution.name
          model = if fallback.model.starts_with?("#{provider}/")
                    fallback.model.split("/", limit: 2)[1]? || fallback.model
                  else
                    fallback.model
                  end
          JSON::Any.new({
            "provider" => JSON::Any.new(provider),
            "model"    => JSON::Any.new(model),
          } of String => JSON::Any)
        end
        explicit_provider = !(agent.provider || agent.provider_ref).nil?
        api_key_source = input.config.providers[resolution.name]? ? SOURCE_GLOBAL : SOURCE_DEFAULT
        sources = {
          "model"     => SOURCE_AGENT,
          "provider"  => explicit_provider ? SOURCE_AGENT : SOURCE_DEFAULT,
          "fallbacks" => fallbacks.empty? ? SOURCE_DEFAULT : SOURCE_AGENT,
          "api_key"   => api_key_source,
        } of String => String
        status = ::Sebas::Agents::ProviderSecretStatus.normalize(input.provider_secret_status)

        {
          "source"    => JSON::Any.new(overall_source(sources)),
          "sources"   => json_sources(sources),
          "model"     => JSON::Any.new(resolution.model),
          "provider"  => JSON::Any.new(resolution.name),
          "fallbacks" => JSON::Any.new(fallbacks),
          "api_key"   => JSON::Any.new({"status" => JSON::Any.new(status)} of String => JSON::Any),
        } of String => JSON::Any
      end

      private def self.limits_section(config : ::Sebas::Platform::Config::Config, agent_id : String,
                                      agent : ::Sebas::Platform::Config::AgentConfig) : Hash(String, JSON::Any)
        memory = ::Sebas::Agents::Memory::Settings.resolve(config, agent_id)
        compaction = ::Sebas::Sessions::Compaction::Settings.resolve(config, agent_id)
        retry_cfg = agent.retry

        agent_memory = agent.memory
        gateway_memory = config.gateway.memory
        agent_inject = agent_memory.try(&.inject)
        gateway_inject = gateway_memory.try(&.inject)
        agent_consolidate = agent_memory.try(&.consolidate)
        gateway_consolidate = gateway_memory.try(&.consolidate)
        agent_history = agent_memory.try(&.history)
        gateway_history = gateway_memory.try(&.history)

        agent_compaction = agent.compaction
        gateway_compaction = config.gateway.compaction
        agent_idle = agent_compaction.try(&.idle)
        gateway_idle = gateway_compaction.try(&.idle)
        agent_token = agent_compaction.try(&.token)
        gateway_token = gateway_compaction.try(&.token)
        model_token = if token_models = gateway_token.try(&.models)
                        token_models[agent.model]?
                      end

        memory_window = agent_memory.try(&.window) || 50
        retry_defaults = ::Sebas::Platform::Config::RetryConfig.new
        sources = {
          "memory.window"                         => memory_window == 50 ? SOURCE_DEFAULT : SOURCE_AGENT,
          "memory.inject.enabled"                 => source_layer(present?(agent_inject.try(&.enabled)), present?(gateway_inject.try(&.enabled))),
          "memory.inject.soul"                    => source_layer(present?(agent_inject.try(&.soul)), present?(gateway_inject.try(&.soul))),
          "memory.inject.memory"                  => source_layer(present?(agent_inject.try(&.memory)), present?(gateway_inject.try(&.memory))),
          "memory.inject.user"                    => source_layer(present?(agent_inject.try(&.user)), present?(gateway_inject.try(&.user))),
          "memory.consolidate.enabled"            => source_layer(present?(agent_consolidate.try(&.enabled)), present?(gateway_consolidate.try(&.enabled))),
          "memory.consolidate.window"             => source_layer(present?(agent_consolidate.try(&.window)), present?(gateway_consolidate.try(&.window))),
          "memory.consolidate.idle_after_seconds" => source_layer(present?(agent_consolidate.try(&.idle_after)), present?(gateway_consolidate.try(&.idle_after))),
          "memory.history.max_lines"              => source_layer(present?(agent_history.try(&.max_lines)), present?(gateway_history.try(&.max_lines))),
          "memory.history.entry_chars"            => source_layer(present?(agent_history.try(&.entry_chars)), present?(gateway_history.try(&.entry_chars))),
          "compaction.enabled"                    => source_layer(present?(agent_idle.try(&.enabled)), present?(gateway_idle.try(&.enabled))),
          "compaction.idle_after_seconds"         => source_layer(present?(agent_idle.try(&.idle_after)), present?(gateway_idle.try(&.idle_after))),
          "compaction.min_tokens"                 => source_layer(present?(agent_idle.try(&.min_tokens)), present?(gateway_idle.try(&.min_tokens))),
          "compaction.prefix_segments"            => source_layer(present?(agent_compaction.try(&.prefix_segments)), present?(gateway_compaction.try(&.prefix_segments))),
          "compaction.token.enabled"              => source_layer(present?(agent_token.try(&.enabled)), present?(gateway_token.try(&.enabled))),
          "compaction.token.ratio"                => source_layer(present?(agent_token.try(&.ratio)), present?(gateway_token.try(&.ratio))),
          "compaction.token.context_window"       => source_layer(present?(agent_token.try(&.context_window)), present?(model_token.try(&.context_window)) || present?(gateway_token.try(&.context_window))),
          "compaction.token.threshold_tokens"     => source_layer(present?(agent_token.try(&.threshold_tokens)), present?(model_token.try(&.threshold_tokens)) || present?(gateway_token.try(&.threshold_tokens))),
          "retry.max_attempts"                    => retry_cfg.max_attempts == retry_defaults.max_attempts ? SOURCE_DEFAULT : SOURCE_AGENT,
          "retry.initial_delay_ms"                => retry_cfg.initial_delay_ms == retry_defaults.initial_delay_ms ? SOURCE_DEFAULT : SOURCE_AGENT,
          "retry.max_delay_ms"                    => retry_cfg.max_delay_ms == retry_defaults.max_delay_ms ? SOURCE_DEFAULT : SOURCE_AGENT,
        } of String => String

        {
          "source"  => JSON::Any.new(overall_source(sources)),
          "sources" => json_sources(sources),
          "memory"  => JSON::Any.new({
            "window" => JSON::Any.new(memory_window.to_i64),
            "inject" => JSON::Any.new({
              "enabled" => JSON::Any.new(memory.inject.enabled),
              "soul"    => JSON::Any.new(memory.inject.soul.to_i64),
              "memory"  => JSON::Any.new(memory.inject.memory.to_i64),
              "user"    => JSON::Any.new(memory.inject.user.to_i64),
            } of String => JSON::Any),
            "consolidate" => JSON::Any.new({
              "enabled"            => JSON::Any.new(memory.consolidate.enabled),
              "window"             => JSON::Any.new(memory.consolidate.window.to_i64),
              "idle_after_seconds" => JSON::Any.new(memory.consolidate.idle_after.total_seconds.to_i64),
            } of String => JSON::Any),
            "history" => JSON::Any.new({
              "max_lines"   => JSON::Any.new(memory.history.max_lines.to_i64),
              "entry_chars" => JSON::Any.new(memory.history.entry_chars.to_i64),
            } of String => JSON::Any),
          } of String => JSON::Any),
          "compaction" => JSON::Any.new({
            "enabled"            => JSON::Any.new(compaction.enabled),
            "idle_after_seconds" => JSON::Any.new(compaction.idle_after.total_seconds.to_i64),
            "min_tokens"         => JSON::Any.new(compaction.min_tokens.to_i64),
            "prefix_segments"    => JSON::Any.new(compaction.prefix_segments.to_i64),
            "token"              => JSON::Any.new({
              "enabled"          => JSON::Any.new(compaction.token_enabled),
              "ratio"            => JSON::Any.new(compaction.token_ratio),
              "context_window"   => JSON::Any.new(compaction.token_context_window.to_i64),
              "threshold_tokens" => JSON::Any.new(compaction.token_threshold_tokens.to_i64),
            } of String => JSON::Any),
          } of String => JSON::Any),
          "retry" => JSON::Any.new({
            "max_attempts"     => JSON::Any.new(retry_cfg.max_attempts.to_i64),
            "initial_delay_ms" => JSON::Any.new(retry_cfg.initial_delay_ms.to_i64),
            "max_delay_ms"     => JSON::Any.new(retry_cfg.max_delay_ms.to_i64),
          } of String => JSON::Any),
        } of String => JSON::Any
      end

      private def self.tools_section(agent : ::Sebas::Platform::Config::AgentConfig,
                                     face : ::Sebas::Tools::Face?) : Hash(String, JSON::Any)
        allow_raw = agent.tools.try(&.allow) || ["*"]
        allow_source = agent.tools ? SOURCE_AGENT : SOURCE_DEFAULT
        allow_json = JSON::Any.new(::Sebas::Tools::ViewProjection.allow_payload(allow_raw))

        if face
          effective = face.effective.names.sort
          excluded = ::Sebas::Tools::ViewProjection.excluded_payload(face)
          excluded.sort_by! { |item| {item["name"].as_s, item["reason"].as_s} }
          sources = {
            "allow"     => allow_source,
            "effective" => allow_source,
            "excluded"  => allow_source,
          } of String => String
          {
            "source"    => JSON::Any.new(overall_source(sources)),
            "sources"   => json_sources(sources),
            "allow"     => allow_json,
            "effective" => JSON::Any.new(effective.map { |name| JSON::Any.new(name) }),
            "excluded"  => JSON::Any.new(excluded),
          } of String => JSON::Any
        else
          sources = {
            "allow"     => allow_source,
            "effective" => SOURCE_UNAVAILABLE,
            "excluded"  => SOURCE_UNAVAILABLE,
          } of String => String
          {
            "source"    => JSON::Any.new(overall_source(sources)),
            "sources"   => json_sources(sources),
            "allow"     => allow_json,
            "effective" => JSON::Any.new(nil),
            "excluded"  => JSON::Any.new(nil),
          } of String => JSON::Any
        end
      end

      private def self.skills_section(agent : ::Sebas::Platform::Config::AgentConfig,
                                      skills_visible : Array(::Sebas::Agents::Skills::Skill)?) : Hash(String, JSON::Any)
        allowlist = agent.skills
        allow_source = allowlist.nil? ? SOURCE_DEFAULT : SOURCE_AGENT
        visible_source = skills_visible.nil? ? SOURCE_UNAVAILABLE : allow_source
        sources = {
          "allowlist" => allow_source,
          "visible"   => visible_source,
        } of String => String
        allowlist_json = allowlist ? JSON::Any.new(allowlist.map { |name| JSON::Any.new(name) }) : JSON::Any.new(nil)
        visible_json = if visible = skills_visible
                         names = visible.map(&.name)
                         names.uniq!
                         names.sort!
                         JSON::Any.new(names.map { |name| JSON::Any.new(name) })
                       else
                         JSON::Any.new(nil)
                       end

        {
          "source"    => JSON::Any.new(overall_source(sources)),
          "sources"   => json_sources(sources),
          "allowlist" => allowlist_json,
          "visible"   => visible_json,
        } of String => JSON::Any
      end

      private def self.present?(value) : Bool
        !value.nil?
      end

      private def self.source_layer(agent_present : Bool, global_present : Bool) : String
        return SOURCE_AGENT if agent_present
        return SOURCE_GLOBAL if global_present
        SOURCE_DEFAULT
      end

      private def self.overall_source(sources : Hash(String, String)) : String
        values = sources.values
        return SOURCE_UNAVAILABLE if values.all? { |value| value == SOURCE_UNAVAILABLE }
        return SOURCE_AGENT if values.includes?(SOURCE_AGENT)
        return SOURCE_GLOBAL if values.includes?(SOURCE_GLOBAL)
        SOURCE_DEFAULT
      end

      private def self.json_sources(sources : Hash(String, String)) : JSON::Any
        JSON::Any.new(sources.each_with_object({} of String => JSON::Any) do |(key, value), memo|
          memo[key] = JSON::Any.new(value)
        end)
      end

      private def self.unavailable_sources(keys : Array(String)) : JSON::Any
        JSON::Any.new(keys.each_with_object({} of String => JSON::Any) do |key, memo|
          memo[key] = JSON::Any.new(SOURCE_UNAVAILABLE)
        end)
      end
    end
  end
end
