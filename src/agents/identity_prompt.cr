# frozen_string_literal: true

require "../providers/providers"
require "../platform/config/schema"
require "../version"

module Sebas
  module Agents
    # 身份块配置继承单点（M11.8-WP1 #1215，契约 agent-identity-prompt.md §5）：
    # 内置默认 → 顶层 identity.inject → agents.<id>.identity.inject，逐字段回退。
    module Identity
      DEFAULT_INJECT_ENABLED = true
      DEFAULT_TIME           = "date"

      record InjectSettings, enabled : Bool, time : String
      record Resolved, inject : InjectSettings

      module Settings
        def self.resolve(config : ::Sebas::Platform::Config::Config, agent_id : String) : Resolved
          global = config.identity.try(&.inject)
          agent_inject = config.agents[agent_id]?.try(&.identity).try(&.inject)
          enabled = resolve_bool(agent_inject.try(&.enabled), global.try(&.enabled), DEFAULT_INJECT_ENABLED)
          time = resolve_time(agent_inject.try(&.time), global.try(&.time), DEFAULT_TIME)
          Resolved.new(InjectSettings.new(enabled, time))
        end

        # Bool 的 false 是有效覆盖，必须按 nil 判而不能用 `||` 回退。
        private def self.resolve_bool(agent_value : Bool?, global_value : Bool?,
                                      fallback : Bool) : Bool
          return agent_value unless agent_value.nil?
          return global_value unless global_value.nil?
          fallback
        end

        private def self.resolve_time(agent_value : String?, global_value : String?,
                                      fallback : String) : String
          value = agent_value || global_value
          return fallback if value.nil?
          ::Sebas::Platform::Config::IDENTITY_TIME_MODES.includes?(value) ? value : fallback
        end
      end
    end

    # 身份事实（字段闭集，契约 §4.1）：不读文件、不读 ENV；事实由调用方从配置与
    # 运行态投影。cwd 不在此结构内，API key / base_url / 配置路径 / peer id /
    # 其他 agent 信息也不在此结构内。
    class IdentityFacts
      getter agent_id : String?
      getter display_name : String?
      getter product : String?
      getter version : String?
      getter model : String?
      getter provider : String?
      getter now : Time?
      getter time_zone : String?
      getter platform : String?
      getter channel : String?
      # 时间渲染模式（config identity.inject.time 的投影，不是额外身份字段；
      # 不参与 build 输出字段闭集）。from_config 把生效模式带入，build(facts)
      # 即可按配置输出 date / timestamp / off；显式 build(facts, time: ...) 可覆盖。
      getter time_mode : String

      def initialize(@agent_id : String? = nil, @display_name : String? = nil,
                     @product : String? = "Sebas", @version : String? = nil,
                     @model : String? = nil, @provider : String? = nil,
                     @now : Time? = nil, @time_zone : String? = nil,
                     @platform : String? = nil, @channel : String? = nil,
                     @time_mode : String = "date")
      end

      # 单一配置投影（契约 §4.3）：只读允许字段；model/provider 取
      # Providers.resolve 的 Resolution 生效值，不手拆 model 前缀。
      def self.from_config(agent : ::Sebas::Platform::Config::AgentConfig,
                           resolved : ::Sebas::Providers::Resolution,
                           *, agent_id : String? = nil,
                           clock : Time? = nil, now : Time? = nil,
                           time_zone : String? = nil, platform : String? = nil,
                           channel : String? = nil,
                           time : String? = nil, time_mode : String? = nil) : IdentityFacts
        build_from_config(agent_id, agent, resolved, clock, now, time_zone,
          platform, channel, time, time_mode)
      end

      # 便利重载：调用方以 agent_id 在前的顺序传入。
      def self.from_config(agent_id : String,
                           agent : ::Sebas::Platform::Config::AgentConfig,
                           resolved : ::Sebas::Providers::Resolution,
                           *, clock : Time? = nil, now : Time? = nil,
                           time_zone : String? = nil, platform : String? = nil,
                           channel : String? = nil,
                           time : String? = nil, time_mode : String? = nil) : IdentityFacts
        build_from_config(agent_id, agent, resolved, clock, now, time_zone,
          platform, channel, time, time_mode)
      end

      def self.from_config(agent : ::Sebas::Platform::Config::AgentConfig,
                           resolved : ::Sebas::Providers::Resolution,
                           agent_id : String,
                           *, clock : Time? = nil, now : Time? = nil,
                           time_zone : String? = nil, platform : String? = nil,
                           channel : String? = nil,
                           time : String? = nil, time_mode : String? = nil) : IdentityFacts
        build_from_config(agent_id, agent, resolved, clock, now, time_zone,
          platform, channel, time, time_mode)
      end

      private def self.build_from_config(agent_id : String?,
                                         agent : ::Sebas::Platform::Config::AgentConfig,
                                         resolved : ::Sebas::Providers::Resolution,
                                         clock : Time?, now : Time?,
                                         time_zone : String?,
                                         platform : String?,
                                         channel : String?,
                                         time : String?, time_mode : String?) : IdentityFacts
        mode = time_mode || time || Identity::DEFAULT_TIME
        unless ::Sebas::Platform::Config::IDENTITY_TIME_MODES.includes?(mode)
          raise ArgumentError.new("invalid identity time mode")
        end
        effective_clock = now || clock || Time.local
        zone = IdentityPrompt.normalize_time_zone(time_zone, effective_clock)
        time_fact = if mode == "off"
                      nil
                    else
                      IdentityPrompt.apply_time_zone(effective_clock, zone)
                    end
        IdentityFacts.new(
          agent_id: agent_id,
          display_name: agent.display_name,
          product: "Sebas",
          version: ::Sebas.version_string,
          model: resolved.model,
          provider: resolved.name,
          now: time_fact,
          time_zone: zone,
          platform: platform || IdentityPrompt.platform_name,
          channel: IdentityPrompt.normalize_channel(channel),
          time_mode: mode,
        )
      end
    end

    # 身份块纯函数组装（M11.8-WP1 #1215，契约 agent-identity-prompt.md §4.2）：
    # 固定小标题与字段顺序；稳定事实在前、时间在最后；空值显式 unknown；
    # 单行转义与换行清理；同一 facts 必得同一输出；不读当前时间（时间由 facts 传入）。
    module IdentityPrompt
      HEADING    = "## Identity and environment"
      RULE_LINES = [
        "When asked who or what you are, answer strictly from this block and the tool list.",
        "If a fact is not listed here, say it is not provided. Never claim to be another",
        "product, model, vendor, or host. Answer in the same language the user used.",
      ]

      def self.build(facts : IdentityFacts, time : String? = nil,
                     time_mode : String? = nil) : String
        mode = time || time_mode || facts.time_mode
        mode = Identity::DEFAULT_TIME unless ::Sebas::Platform::Config::IDENTITY_TIME_MODES.includes?(mode)

        lines = [] of String
        lines << HEADING
        lines << ""
        lines << "- Agent: #{sanitize(facts.agent_id) || "unknown"} (#{sanitize(facts.display_name) || "unknown"})"
        lines << "- Product: #{product_value(facts)}"
        lines << "- Model: #{sanitize(facts.model) || "unknown"}"
        lines << "- Provider: #{sanitize(facts.provider) || "unknown"}"
        lines << "- Platform: #{sanitize(facts.platform) || "unknown"}"
        if channel = sanitize(normalize_channel(facts.channel))
          lines << "- Channel: #{channel}"
        end
        unless mode == "off"
          lines << time_line(facts, mode)
        end
        lines << ""
        lines.concat(RULE_LINES)
        lines.join("\n")
      end

      def self.platform_name : String
        {% if flag?(:linux) %}
          "linux"
        {% elsif flag?(:windows) %}
          "windows"
        {% elsif flag?(:darwin) %}
          "macos"
        {% else %}
          "unknown"
        {% end %}
      end

      # 从五段会话键取来源渠道类型；只认渠道类型闭集，内部会话（collaboration /
      # fork / subagent / hooks）不产生 Channel 行。
      def self.channel_from_session_key(session_key : String) : String?
        parts = session_key.split(":")
        return unless parts.size >= 5 && parts[0]? == "agent"
        channel = parts[3]?
        return if channel.nil?
        ::Sebas::Platform::Config::CHANNEL_TYPES.includes?(channel) ? channel : nil
      end

      # 只写渠道类型；防御性截断 "channel:account:peer" 形态，避免账号/peer 进块。
      def self.normalize_channel(channel : String?) : String?
        raw = channel.try(&.strip)
        return if raw.nil? || raw.empty?
        first = raw.split(":", 2).first?
        return if first.nil? || first.strip.empty?
        first.strip
      end

      def self.normalize_time_zone(time_zone : String?, clock : Time) : String?
        raw = time_zone.try(&.strip)
        return raw unless raw.nil? || raw.empty?
        clock.location.name
      end

      # 将时钟按 time_zone 转成目标时区；支持 ±HH:MM 固定偏移、UTC 与 IANA 名。
      # 无法解析时保留原时钟（不抛错，不阻断 turn）。
      def self.apply_time_zone(time : Time, time_zone : String?) : Time
        raw = time_zone.try(&.strip)
        return time if raw.nil? || raw.empty?
        if match = raw.match(/\A([+-])(\d{2}):?(\d{2})\z/)
          sign = match[1] == "-" ? -1 : 1
          offset = sign * (match[2].to_i * 3600 + match[3].to_i * 60)
          return time.in(::Time::Location.fixed(raw, offset))
        end
        if raw.upcase == "UTC" || raw == "Z"
          return time.in(::Time::Location::UTC)
        end
        begin
          time.in(::Time::Location.load(raw))
        rescue ::Exception
          time
        end
      end

      # 解析本次请求的生效 Resolution（契约 §6.2）：生产配置走 Providers.resolve；
      # 测试/自定义 provider 的伪模型（Providers.resolve 无法解析）才回退到同规则的
      # provider/model 归一，保证 turn 不因身份块组装失败。不读 api_key/base_url。
      def self.resolution_for(config : ::Sebas::Platform::Config::Config,
                              agent : ::Sebas::Platform::Config::AgentConfig) : ::Sebas::Providers::Resolution
        provider = agent.provider
        provider_ref = agent.provider_ref
        model = agent.model
        name = provider || provider_ref || model.split("/").first?
        name = name.try { |candidate| candidate.strip.empty? ? nil : candidate.strip }
        pcfg = name.try { |provider_name| config.providers[provider_name]? }
        cfg = pcfg.try do |entry|
          ::Sebas::Providers::ProviderCfg.new(
            entry.api_key, entry.base_url, entry.protocol, entry.allow_insecure_http?)
        end
        spec = name.try { |provider_name| ::Sebas::Providers.spec_for(provider_name) }
        begin
          ::Sebas::Providers.resolve(provider, provider_ref, model, cfg, spec, nil, nil)
        rescue ::Sebas::Providers::ProviderResolveError
          fallback_resolution(provider, provider_ref, model)
        end
      end

      private def self.fallback_resolution(provider : String?, provider_ref : String?,
                                           model : String) : ::Sebas::Providers::Resolution
        name = provider || provider_ref || model.split("/").first?
        name = name.try { |candidate| candidate.strip.empty? ? nil : candidate.strip } || "unknown"
        model_name = model.starts_with?("#{name}/") ? (model.split("/", limit: 2)[1]? || model) : model
        model_name = "unknown" if model_name.strip.empty?
        ::Sebas::Providers::Resolution.new(name, model_name, "", "", nil)
      end

      # fallback 候选命中时改写 system 首段身份块中的 Model/Provider 行（保持
      # 块内其他事实与顺序不变；身份块关闭或无块时原样返回）。
      def self.rewrite_model_provider(text : String, model : String?, provider : String?) : String
        return text unless text.starts_with?(HEADING)
        lines = text.split("\n")
        in_block = false
        rewritten = lines.map do |line|
          if line == HEADING
            in_block = true
            line
          elsif in_block
            if line.starts_with?("- Model:")
              "- Model: #{sanitize(model) || "unknown"}"
            elsif line.starts_with?("- Provider:")
              "- Provider: #{sanitize(provider) || "unknown"}"
            elsif line.starts_with?("When asked")
              in_block = false
              line
            else
              line
            end
          else
            line
          end
        end
        rewritten.join("\n")
      end

      # 单行转义与换行清理：换行/制表转字面量，控制字符清理，列表/标题标记转义，
      # 避免字段值破坏块结构或注入额外指令。空串按缺失处理（调用方写 unknown）。
      def self.sanitize(value : String?) : String?
        return if value.nil?
        cleaned = value.to_s
        cleaned = cleaned.gsub("\r\n", "\\n")
          .gsub("\r", "\\r")
          .gsub("\n", "\\n")
          .gsub("\t", "\\t")
        cleaned = cleaned.gsub(/[[:cntrl:]]/, " ")
        cleaned = cleaned.strip
        return if cleaned.empty?
        if cleaned.matches?(/\A[-*+>#]/)
          cleaned = "\\#{cleaned}"
        end
        cleaned
      end

      private def self.product_value(facts : IdentityFacts) : String
        product = sanitize(facts.product)
        version = sanitize(facts.version)
        if product && version
          "#{product} #{version}"
        elsif product
          product
        elsif version
          version
        else
          "unknown"
        end
      end

      private def self.time_line(facts : IdentityFacts, mode : String) : String
        now = facts.now
        if now.nil?
          return mode == "timestamp" ? "- Time: unknown" : "- Date: unknown"
        end
        case mode
        when "timestamp"
          converted = apply_time_zone(now, facts.time_zone)
          "- Time: #{converted.to_s("%Y-%m-%dT%H:%M%:z")}"
        else
          converted = apply_time_zone(now, facts.time_zone)
          "- Date: #{converted.to_s("%Y-%m-%d")}"
        end
      end
    end
  end
end
