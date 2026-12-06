# spec-external-ok: 脱敏用例里的 provider 端点字面量，只做字符串替换断言
require "spec"
require "log/spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"

module Sebas
  describe "secrets 收敛（M4.2-WP4，semantics §5.3）" do
    it "配置明文 api_key 迁 vault 且配置树抹除（幂等可重跑）" do
      dir = gateway_tmp_dir("secrets-migrate")
      yaml = <<-YAML
        agents:
          main: { model: fake/chat, api_key: sk-secret-123 }
        YAML
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      config.agents["main"].api_key.should eq("sk-secret-123")

      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
      end

      # 配置树抹除：明文不出现在运行期配置
      config.agents["main"].api_key.should be_nil
      # vault 承接：按 (agent, name, api_key) 命名空间取回原值
      gateway.vault.get("agent", "main", "api_key").should eq("sk-secret-123")
      gateway.shutdown

      # 幂等可重跑：复用已抹除明文的同一 config 对象重建 Gateway →
      # 从 vault 恢复凭据映射（provider 仍能拿到 key）、vault 值稳定
      gateway2 = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
        ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
      end
      config.agents["main"].api_key.should be_nil
      gateway2.vault.get("agent", "main", "api_key").should eq("sk-secret-123")
      gateway2.shutdown
    end

    it "provider 工厂经热更新收到 vault 解析出的 key（无凭据直读路径：key 走参数注入）" do
      dir = gateway_tmp_dir("secrets-factory")
      yaml = <<-YAML
        agents:
          main: { model: fake/chat, api_key: sk-vault-key-9 }
        YAML
      config_path = dir / "config.yaml"
      File.write(config_path, yaml)
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      received = [] of String?
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, key|
        received << key
        ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
      end
      # 触发 provider 构建（懒构造：apply_config 经 factory.call 注入 vault key）
      gateway.trigger_reload
      gateway.shutdown
      # wrapped factory 把 vault key 注入用户工厂——provider 拿到凭据但配置树无明文
      received.compact.should contain("sk-vault-key-9")
      config.agents["main"].api_key.should be_nil
    end

    it "热更新带入的明文 api_key 同样收敛（trigger_reload 路径）" do
      dir = gateway_tmp_dir("secrets-hotreload")
      yaml = <<-YAML
        agents:
          main: { model: fake/chat }
        YAML
      config_path = dir / "config.yaml"
      File.write(config_path, yaml)
      config = ::Sebas::Platform::Config::Loader.from_content(yaml)
      gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, _key|
        ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
      end
      # 热更新：改配置文件带明文 api_key → trigger_reload → apply_config 迁移
      hot_yaml = <<-YAML
        agents:
          main: { model: fake/chat, api_key: sk-hot-reload-7 }
        YAML
      File.write(config_path, hot_yaml)
      gateway.trigger_reload
      gateway.config.agents["main"].api_key.should be_nil
      gateway.vault.get("agent", "main", "api_key").should eq("sk-hot-reload-7")
      gateway.shutdown
    end

    describe "provider 层密钥（#214）" do
      it "providers.<name>.api_key 迁 vault 走 provider 命名空间且配置树抹除" do
        dir = gateway_tmp_dir("provider-vault")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-provider-1
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
          YAML
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        config.providers["deepseek"].api_key.should eq("sk-provider-1")
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        config.providers["deepseek"].api_key.should be_nil
        gateway.vault.get("provider", "deepseek", "api_key").should eq("sk-provider-1")
        gateway.shutdown
      end

      it "两个 agent 引用同一 provider，工厂各收到同一份密钥（一份配置共享）" do
        dir = gateway_tmp_dir("provider-shared")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-one-for-two
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
            work: { provider: deepseek, model: deepseek-reasoner }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        received = {} of String => String?
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |agent, key|
          received[agent.model] = key
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        gateway.trigger_reload
        gateway.shutdown
        received["deepseek-chat"].should eq("sk-one-for-two")
        received["deepseek-reasoner"].should eq("sk-one-for-two")
      end

      it "轮换 provider 密钥经热更新传播到全部引用 agent（下一 turn 生效）" do
        dir = gateway_tmp_dir("provider-rotate")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-rotate-old
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
            work: { provider: deepseek, model: deepseek-reasoner }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        received = [] of String?
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, key|
          received << key
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        gateway.trigger_reload
        old_calls = received.compact.size
        old_calls.should eq(2) # 两个 agent 各一次，均为旧密钥

        hot_yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-rotate-new
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
            work: { provider: deepseek, model: deepseek-reasoner }
          YAML
        File.write(config_path, hot_yaml)
        gateway.trigger_reload
        gateway.shutdown
        news = received.compact
        news.count("sk-rotate-old").should eq(2)
        news.count("sk-rotate-new").should eq(2)
        gateway.vault.get("provider", "deepseek", "api_key").should eq("sk-rotate-new")
      end

      it "生产可靠性装配为每个备用 provider 读取独立 vault 密钥" do
        dir = gateway_tmp_dir("provider-resilient-fallback-keys")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-primary-vault
            anthropic:
              api_key: sk-backup-vault
          agents:
            main:
              provider: deepseek
              model: deepseek-chat
              retry: { max_attempts: 1 }
              fallbacks:
                - { model: deepseek-reasoner }
                - { provider: anthropic, model: claude-sonnet-4 }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s,
          resilient_providers: true) do |_agent, _key|
          raise "test factory must not replace production reliability assembly"
        end
        gateway.trigger_reload
        provider = gateway.providers.for_agent("main") { raise "reload should have installed provider" }
        provider.should be_a(::Sebas::Providers::ResilientProvider)
        provider.model.should eq("deepseek-chat")
        gateway.vault.get("provider", "anthropic", "api_key").should eq("sk-backup-vault")
        gateway.shutdown
      end

      it "跨 provider 备用缺少独立密钥时装配失败，不借用主 provider 密钥" do
        yaml = <<-YAML
          providers:
            deepseek: { api_key: sk-primary }
            anthropic:
              base_url: https://api.anthropic.com/v1
              protocol: anthropic
          agents:
            main:
              provider: deepseek
              model: deepseek-chat
              fallbacks:
                - { provider: anthropic, model: claude-sonnet-4 }
          YAML
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        ::Sebas::Platform::Config::CURRENT.set(config)
        expect_raises(Exception, /no api_key resolved for provider 'anthropic'/) do
          ::Sebas::Platform::CLI::GatewaySecrets.default_provider(config.agents["main"], "sk-primary")
        end
      end

      it "allow_insecure_http 经 provider 配置解析，装配时 WARN 明文风险" do
        plain_yaml = <<-YAML
          providers:
            relay:
              api_key: sk-relay
              base_url: http://relay.example.com/v1
              allow_insecure_http: true
          agents:
            main: { provider: relay, model: m1 }
          YAML
        plain = ::Sebas::Platform::Config::Loader.from_content(plain_yaml)
        ::Sebas::Platform::Config::CURRENT.set(plain)
        # 装配 WARN 依赖 resolution.allow_insecure_http=true，即配置→决议透传成立；
        # HttpProvider 按该标志放行明文的行为由 spec/providers/providers_spec.cr 覆盖。
        ::Log.capture("*", :warn) do |logs|
          provider = ::Sebas::Platform::CLI::GatewaySecrets.default_provider(plain.agents["main"], "sk-relay")
          provider.should be_a(::Sebas::Providers::ResilientProvider)
          logs.check(:warn, /allows plain HTTP/)
        end

        # https 端点即使开关打开也不产生 WARN（没有明文风险）
        secure_yaml = <<-YAML
          providers:
            relay:
              api_key: sk-relay
              base_url: https://relay.example.com/v1
              allow_insecure_http: true
          agents:
            main: { provider: relay, model: m1 }
          YAML
        secure = ::Sebas::Platform::Config::Loader.from_content(secure_yaml)
        ::Sebas::Platform::Config::CURRENT.set(secure)
        ::Log.capture("*", :warn) do |logs|
          ::Sebas::Platform::CLI::GatewaySecrets.default_provider(secure.agents["main"], "sk-relay")
          logs.empty
        end
      end

      it "热更新缺备用密钥时明确拒绝且不提交 Gateway 配置" do
        dir = gateway_tmp_dir("provider-resilient-reload-reject")
        yaml = <<-YAML
          providers:
            deepseek: { api_key: sk-primary }
          agents:
            main: { provider: deepseek, model: deepseek-chat }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s,
          resilient_providers: true) do |_agent, _key|
          raise "test factory must not replace production reliability assembly"
        end
        gateway.trigger_reload["accepted"].as_bool.should be_true
        old_provider = gateway.providers.for_agent("main") { raise "provider missing" }
        old_rules = gateway.rules
        bad_yaml = <<-YAML
          providers:
            deepseek: { api_key: sk-primary }
            anthropic:
              base_url: https://api.anthropic.com/v1
              protocol: anthropic
          agents:
            main:
              provider: deepseek
              model: deepseek-chat
              fallbacks:
                - { provider: anthropic, model: claude-sonnet-4 }
          YAML
        File.write(config_path, bad_yaml)
        result = gateway.trigger_reload
        result["accepted"].as_bool.should be_false
        result["errors"].as_a.join("\n").should contain("no api_key resolved for provider 'anthropic'")
        gateway.config.agents["main"].fallbacks.should be_empty
        current = ::Sebas::Platform::Config::CURRENT.get
        current.agents["main"].fallbacks.should be_empty
        current.agents["main"].model.should eq("deepseek-chat")
        current.providers.has_key?("anthropic").should be_false
        gateway.rules.should be(old_rules)
        gateway.providers.for_agent("main") { raise "provider replaced unexpectedly" }.should be(old_provider)
        gateway.shutdown
      end

      it "reload 失败回滚密钥映射：旧式 agent key 在回滚后仍可解析" do
        dir = gateway_tmp_dir("provider-resilient-reload-rollback")
        yaml = <<-YAML
          providers:
            deepseek:
              base_url: https://api.deepseek.com
          agents:
            main:
              provider: deepseek
              model: deepseek-chat
              api_key: sk-legacy-keep
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s,
          resilient_providers: true) do |_agent, _key|
          raise "test factory must not replace production reliability assembly"
        end
        gateway.trigger_reload["accepted"].as_bool.should be_true
        bad_yaml = <<-YAML
          providers:
            deepseek:
              base_url: https://api.deepseek.com
            anthropic:
              base_url: https://api.anthropic.com/v1
              protocol: anthropic
          agents:
            main:
              provider: deepseek
              model: deepseek-chat
              api_key: sk-legacy-keep
              fallbacks:
                - { provider: anthropic, model: claude-sonnet-4 }
          YAML
        File.write(config_path, bad_yaml)
        gateway.trigger_reload["accepted"].as_bool.should be_false

        # 回滚后，旧 CURRENT 的 agent 仍能经生产解析路径拿到原 agent 级密钥。
        old_agent = ::Sebas::Platform::Config::CURRENT.get.agents["main"]
        factory = gateway.wire_secret_factory(->(_a : ::Sebas::Platform::Config::AgentConfig, _k : String?) {
          raise "resilient path must not call original factory"
        }, true)
        rebuilt = factory.call(old_agent, nil)
        rebuilt.as(::Sebas::Providers::ResilientProvider).model.should eq("deepseek-chat")
        gateway.vault.get("agent", "main", "api_key").should eq("sk-legacy-keep")
        gateway.vault.get("provider", "anthropic", "api_key").should be_nil
        gateway.shutdown
      end

      it "历史 vault 里的未展开占位符在启动时被清除（#223）" do
        dir = gateway_tmp_dir("provider-placeholder-purge")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: sk-real
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
          YAML
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        # 预置历史密文：直接写入 placeholder，模拟旧版本迁移结果。
        # keyring 必须与 Gateway 同源：Windows 上 Gateway 走 Credential Manager
        # （凭据项按 vault basename 共享），若此处用 nil 走 master.key 文件回退，
        # 两把主密钥不一致 → Gateway 读预置条目时 GCM tag 校验失败（CI 实测）。
        pre_keyring =
          {% if flag?(:windows) %}
            ::Sebas::Platform::Keys::WinCredentialStore.new
          {% else %}
            nil
          {% end %}
        pre = ::Sebas::Platform::Keys::EncryptedFileVault.open(dir / "secrets.vault", pre_keyring)
        pre.set("provider", "deepseek", "api_key", "${LLM_API_KEY}")
        pre.set("agent", "main", "api_key", "$LLM_API_KEY")

        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        # 配置里有真 key，迁移覆盖了 provider 条目；agent 条目无明文，被清除
        gateway.vault.get("provider", "deepseek", "api_key").should eq("sk-real")
        gateway.vault.get("agent", "main", "api_key").should be_nil
        gateway.shutdown
      end

      it "未展开占位符不经 vault 迁移，也不会被当成密钥恢复（#223）" do
        dir = gateway_tmp_dir("provider-placeholder-guard")
        yaml = <<-YAML
          providers:
            deepseek:
              api_key: ${LLM_API_KEY}
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat }
          YAML
        # loader 现在会在缺变量时拒启；这里直接构造 config 绕过 loader（值保持
        # 字面量），验证装配层兜底不会把占位符写进 vault。不改进程 ENV。
        raw_config = ::Sebas::Platform::Config::Config.from_yaml(yaml)
        gateway = ::Sebas::Platform::CLI::Gateway.new(raw_config, dir) do |_agent, _key|
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        gateway.vault.get("provider", "deepseek", "api_key").should be_nil
        gateway.shutdown
      end

      it "旧式主模型前缀下，省略 provider 的备用继承主 provider 与 key" do
        dir = gateway_tmp_dir("provider-legacy-resilient-fallback")
        yaml = <<-YAML
          agents:
            main:
              model: deepseek/chat
              api_key: sk-legacy-resilient
              retry: { max_attempts: 1 }
              fallbacks:
                - { model: deepseek-reasoner }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s,
          resilient_providers: true) do |_agent, _key|
          raise "test factory must not replace production reliability assembly"
        end
        gateway.trigger_reload
        gateway.providers.for_agent("main") { raise "reload should have installed provider" }
          .should be_a(::Sebas::Providers::ResilientProvider)
        gateway.shutdown
      end

      it "遗留 agent 级 api_key 过渡可用：provider 无密钥时回退 agent 密钥" do
        dir = gateway_tmp_dir("provider-legacy-fallback")
        yaml = <<-YAML
          providers:
            deepseek:
              base_url: https://api.deepseek.com
          agents:
            main: { provider: deepseek, model: deepseek-chat, api_key: sk-legacy-agent }
          YAML
        config_path = dir / "config.yaml"
        File.write(config_path, yaml)
        config = ::Sebas::Platform::Config::Loader.from_content(yaml)
        received = [] of String?
        gateway = ::Sebas::Platform::CLI::Gateway.new(config, dir, config_path.to_s) do |_agent, key|
          received << key
          ::Sebas::Providers::FakeProvider.new("fake", ["ok"])
        end
        gateway.trigger_reload
        gateway.shutdown
        received.compact.should contain("sk-legacy-agent")
      end
    end
  end
end
