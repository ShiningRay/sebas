# Gateway secrets 收敛（M4.2-WP4，#49，自 gateway.cr 拆分）：
# 配置明文 api_key 迁 vault（幂等）+ 配置树抹除 + provider 解析键记录。
# 本 module 由 Gateway include，方法直接访问宿主实例变量——拆分只改代码
# 组织，不改行为（同 gateway_dispatch.cr 模式）。
#
# #214 扩展：provider 层（providers.<name>）密钥迁 vault 走 ("provider", name)
# 命名空间；wrapped factory 密钥决议 provider 级 > agent 级（遗留过渡），
# 同一 provider 的全部引用 agent 共享一份密钥，热更新轮换下个 turn 生效。
require "../config/reload" # default_provider 读 Config::CURRENT（显式声明依赖）
require "../../providers/resilience"
require "./identity_candidate_provider"

module Sebas
  module Platform
    module CLI
      # 生产 provider 装配（#214，模块级——原 Gateway.default_provider 迁入）：
      # 决议（Providers.resolve 纯函数）→ HttpProvider。provider 级配置
      # （base_url/protocol）读 Config::CURRENT 快照——initialize 与 reload
      # 都先 set 再 apply，工厂调用时序上新配置必已就位；密钥不在此处解析
      # （GatewaySecrets 包装工厂经 key 参数注入，provider 级 > agent 级遗留）。
      module GatewaySecrets
        def self.default_provider(agent : Config::AgentConfig, api_key : String?,
                                  fallback_keys : Hash(String, String?) = {} of String => String?) : Providers::Provider
          primary_name = agent.provider || agent.provider_ref || agent.model.split("/").first?
          primary_resolution, primary_provider = http_provider_with_resolution(
            agent.provider, agent.provider_ref, agent.model, api_key)
          candidates = [IdentityCandidateProvider.new(primary_provider, primary_resolution).as(Providers::Provider)]
          agent.fallbacks.each do |fallback|
            provider_name = fallback.provider || primary_name
            # 显式跨 provider 使用自己的 vault key；省略 provider 的条目继承主 key，
            # 包括旧式 `<provider>/<model>` 主模型写法。
            fallback_key = fallback.provider ? fallback_keys[fallback.provider]? : api_key
            fallback_resolution, fallback_provider = http_provider_with_resolution(
              provider_name, nil, fallback.model, fallback_key)
            candidates << IdentityCandidateProvider.new(fallback_provider, fallback_resolution).as(Providers::Provider)
          end
          retry_cfg = agent.retry
          policy = Providers::RetryPolicy.new(retry_cfg.max_attempts,
            retry_cfg.initial_delay_ms.milliseconds, retry_cfg.max_delay_ms.milliseconds)
          Providers::ResilientProvider.new(candidates, policy)
        end

        private def self.http_provider(provider : String?, provider_ref : String?, model : String,
                                       api_key : String?) : Providers::HttpProvider
          http_provider_with_resolution(provider, provider_ref, model, api_key)[1]
        end

        private def self.http_provider_with_resolution(provider : String?, provider_ref : String?,
                                                       model : String, api_key : String?) : {Providers::Resolution, Providers::HttpProvider}
          name = provider || provider_ref || model.split("/").first?
          name = name.try { |candidate| candidate.strip.empty? ? nil : candidate.strip }
          pcfg = name.try { |provider_name| Config::CURRENT.get.providers[provider_name]? }
          cfg = pcfg.try { |entry| Providers::ProviderCfg.new(entry.api_key, entry.base_url, entry.protocol, entry.allow_insecure_http?) }
          spec = name.try { |provider_name| Providers.spec_for(provider_name) }
          resolution = Providers.resolve(provider, provider_ref, model, cfg, spec, nil, api_key)
          key = resolution.api_key
          if key.nil? || key.strip.empty?
            raise ::Exception.new(
              "no api_key resolved for provider '#{resolution.name}': set providers.#{resolution.name}.api_key or legacy agents.<name>.api_key")
          end
          if resolution.allow_insecure_http && !resolution.base_url.downcase.starts_with?("https://")
            Log.warn { "provider '#{resolution.name}' allows plain HTTP (allow_insecure_http=true): credentials will traverse the network unencrypted (endpoint=#{resolution.base_url})" }
          end
          http = Providers::HttpProvider.new(
            Providers::Spec.new(resolution.name, resolution.base_url, resolution.format,
              resolution.allow_insecure_http),
            resolution.model, key)
          {resolution, http}
        end

        # 构建生产工厂时一次性读取各备用 provider 的 vault 密钥；捕获表只含
        # 内存中的 secret 值，不写日志、不回落主 provider 密钥伪装跨厂商回退。
        def self.fallback_keys_for(agent : Config::AgentConfig,
                                   secrets : Hash(String, String)) : Hash(String, String?)
          keys = {} of String => String?
          agent.fallbacks.each do |fallback|
            if name = fallback.provider
              keys[name] = secrets[name]?
            end
          end
          keys
        end

        # secrets vault（M4.2-WP4）：AES-256-GCM 静态加密（主密钥 OS keyring，
        # 降级 0600 主密钥文件）；分身执行面无凭据直读路径（provider 句柄封装）。
        getter vault : Keys::EncryptedFileVault
        getter lifecycle_store : Sessions::Lifecycle::Store
        @provider_factory : Proc(Config::AgentConfig, String?, Providers::Provider)
        # agent 名 → vault 解析 key（遗留 agent 级 api_key 过渡通道，#214）
        @agent_keys : Hash(String, String) = Hash(String, String).new
        # provider 名 → vault 解析 key（#214：provider 级密钥，多 agent 共享）
        @provider_secrets : Hash(String, String) = Hash(String, String).new
        # agent 名 → 最新实例（migrate_secrets 维护）：wrapped factory 按实例
        # 身份反查名字，注入 vault 解析 key（热更新换 @config 引用不依赖）。
        @agent_instances : Hash(String, Config::AgentConfig) = Hash(String, Config::AgentConfig).new

        # 热更新失败回滚用：迁移前快照密钥映射与本次可能被覆盖的 vault 原值。
        # 只保存内存中的 secret 值，不写日志、不落盘。
        record SecretSnapshot,
          provider_secrets : Hash(String, String),
          agent_keys : Hash(String, String),
          agent_instances : Hash(String, Config::AgentConfig),
          vault_provider_keys : Hash(String, String?),
          vault_agent_keys : Hash(String, String?)

        def snapshot_secrets(config : Config::Config) : SecretSnapshot
          provider_vault = {} of String => String?
          config.providers.each_key do |name|
            provider_vault[name] = vault.get("provider", name, "api_key")
          end
          agent_vault = {} of String => String?
          config.agents.each_key do |name|
            agent_vault[name] = vault.get("agent", name, "api_key")
          end
          SecretSnapshot.new(@provider_secrets.dup, @agent_keys.dup, @agent_instances.dup,
            provider_vault, agent_vault)
        end

        # 失败路径：恢复内存映射与 vault 原值（原本不存在则删除本次写入）。
        def restore_secrets(snapshot : SecretSnapshot) : Nil
          @provider_secrets = snapshot.provider_secrets
          @agent_keys = snapshot.agent_keys
          @agent_instances = snapshot.agent_instances
          snapshot.vault_provider_keys.each do |name, value|
            if value
              vault.set("provider", name, "api_key", value)
            else
              vault.delete("provider", name, "api_key")
            end
          end
          snapshot.vault_agent_keys.each do |name, value|
            if value
              vault.set("agent", name, "api_key", value)
            else
              vault.delete("agent", name, "api_key")
            end
          end
        end

        # 工厂包装：先按 provider 级密钥决议（provider > agent 遗留），注入
        # vault 解析 key（热更新换 @config 引用不依赖 @agent_instances 之外的状态）。
        def wire_secret_factory(original_factory : Proc(Config::AgentConfig, String?, Providers::Provider),
                                resilient : Bool = false) : Proc(Config::AgentConfig, String?, Providers::Provider)
          ->(agent : Config::AgentConfig, key : String?) : Providers::Provider {
            if resilient
              GatewaySecrets.default_provider(agent, resolve_secret(agent) || key,
                GatewaySecrets.fallback_keys_for(agent, @provider_secrets))
            else
              original_factory.call(agent, resolve_secret(agent) || key)
            end
          }
        end

        # 平台 keyring 装配：Windows Credential Manager（M1-WP7 FFI spike 实测），
        # 非 Windows nil → vault 主密钥文件 0600 降级。
        private def platform_keyring : ::Sebas::Platform::Keys::WinCredentialStore?
          {% if flag?(:windows) %}
            ::Sebas::Platform::Keys::WinCredentialStore.new
          {% else %}
            nil
          {% end %}
        end

        # provider 名判定（与 Providers.resolve 同序）：显式 provider >
        # provider_ref（兼容）> model 前缀推断（遗留）
        private def provider_name_for(agent : Config::AgentConfig) : String?
          name = agent.provider || agent.provider_ref || agent.model.split("/").first?
          name.try { |candidate| candidate.strip.empty? ? nil : candidate.strip }
        end

        # 密钥决议（#214）：provider 级 > agent 级（遗留过渡）> nil（回退
        # original_factory 的 key 参数）。
        private def resolve_secret(agent : Config::AgentConfig) : String?
          if name = provider_name_for(agent)
            secret = @provider_secrets[name]?
            return secret if secret
          end
          agent_name = @agent_instances.find { |_, candidate| candidate.same?(agent) }.try(&.[0])
          agent_name.try { |registered| @agent_keys[registered]? }
        end

        # 明文凭据迁移（M4.2-WP4 §5.3，幂等可重跑；#214 扩展 provider 层）：
        # 配置树 api_key 非空 → 写 vault（覆盖写幂等）+ 内存抹除（setter 置 nil）
        # + 记录解析键。热更新路径（apply_config）同样走此收敛——provider 级
        # 密钥轮换在此刷新 @provider_secrets，随后 apply_config 重建全部引用
        # agent 的 provider 实例（下个 turn 生效）。
        #
        # #223：未展开的环境占位符（配置里残留 `${VAR}`）绝不可入 vault——
        # loader 已改为拒启，这里再拦一层兜底，防止其他调用方绕过 loader。
        def migrate_secrets(config : Config::Config) : Nil
          config.providers.each do |name, pcfg|
            key = pcfg.api_key
            if key
              if placeholder_secret?(key)
                Log.error { "refusing to migrate unresolved placeholder to vault for provider #{name}" }
                pcfg.api_key = nil
                next
              end
              vault.set("provider", name, "api_key", key)
              @provider_secrets[name] = key
              pcfg.api_key = nil # 配置树抹除明文（setter）
              Log.info { "credential migrated to vault for provider #{name} (plaintext removed from config tree)" }
            else
              # 配置无明文（重建/重跑路径）：从 vault 恢复凭据映射
              restored = vault.get("provider", name, "api_key")
              @provider_secrets[name] = restored if restored
            end
          end
          config.agents.each do |name, agent|
            @agent_instances[name] = agent
            key = agent.api_key
            if key
              if placeholder_secret?(key)
                Log.error { "refusing to migrate unresolved placeholder to vault for agent #{name}" }
                agent.api_key = nil
                next
              end
              vault.set("agent", name, "api_key", key)
              @agent_keys[name] = key
              agent.api_key = nil # 配置树抹除明文（setter）
              Log.info { "credential migrated to vault for agent #{name} (plaintext removed from config tree)" }
            else
              # 配置无明文（重建/重跑路径）：从 vault 恢复凭据映射——wrapped
              # factory 依赖 @agent_keys 注入，缺失会让 provider 拿到 nil
              restored = vault.get("agent", name, "api_key")
              @agent_keys[name] = restored if restored
            end
          end
          # #560：渠道凭据引用在这里解析成真值（缺条目抛 CredentialRefError，
          # 启动失败而不是半可用）。放这里是为了 gateway.cr 守住 400 行约定。
          resolve_channel_credentials(config)
        end

        # 未展开占位符识别：整串形如 `${VAR}` / `$VAR`（含被引号包裹）。
        PLACEHOLDER_SECRET = /\A["']?\$[A-Za-z_][A-Za-z0-9_]*["']?\z|\A["']?\$\{[A-Za-z_][A-Za-z0-9_]*\}["']?\z/

        private def placeholder_secret?(value : String) : Bool
          value.strip.matches?(PLACEHOLDER_SECRET)
        end

        # 启动清理（#223）：历史 vault 里可能存着 `"${LLM_API_KEY}"` 这样的字面量
        # （旧 loader 不拦未展开占位符，直接迁移进了 vault）。这些条目永远无法
        # 通过 provider 认证，留着只会在「配置无明文密钥」时被当成真密钥恢复。
        # provider/agent 两个命名空间都扫：不打印值，只报键名。
        def purge_placeholder_secrets : Nil
          purged = [] of String
          @config.providers.each_key do |name|
            if value = vault.get("provider", name, "api_key")
              if placeholder_secret?(value)
                vault.delete("provider", name, "api_key")
                purged << "provider #{name}"
              end
            end
          end
          @config.agents.each_key do |name|
            if value = vault.get("agent", name, "api_key")
              if placeholder_secret?(value)
                vault.delete("agent", name, "api_key")
                purged << "agent #{name}"
              end
            end
          end
          unless purged.empty?
            Log.warn { "purged unresolved placeholder entries from vault (#{purged.join(", ")}); set the real value in the environment or .env" }
          end
        end
      end
    end
  end
end
