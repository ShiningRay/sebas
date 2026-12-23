# spec-external-ok: YAML 插值与校验用例：URL 是待解析的配置文本，不是请求目标
require "spec"
require "../../../src/platform/config/loader"

module Sebas
  module Platform
    module Config
      VALID_YAML = <<-YAML
        channels:
          email:
            accounts:
              - id: personal-mailbox
                platform: imap.example.com
                receive: imap-idle
                smtp: { host: smtp.example.com, port: 465, tls: implicit }
                credentials:
                  user: someone@example.com
                  password: secret
        agents:
          main:
            model: deepseek/chat
            api_key: sk-test
            memory: { window: 50 }
            tools: { allow: ["*"] }
        bindings:
          - { channel: email, account: personal-mailbox, peer: "*", agent: main }
        gateway:
          http: { bind: 127.0.0.1, port: 18790, auth: token }
          ipc: { mode: auto, port: 18791 }
          data_dir: data
        YAML

      describe Loader do
        it "rejects receive: gmail-api fail-closed (M8.1-WP7 #240)" do
          yaml = VALID_YAML.sub("receive: imap-idle", "receive: gmail-api")
          ex = expect_raises(ValidationError) { Loader.from_content(yaml) }
          ex.message.to_s.should contain("Gmail API 路线未实现")
          ex.message.to_s.should contain("imap-idle")
        end

        it "keeps smtp.host optional so legacy configs still load" do
          yaml = VALID_YAML.sub("smtp: { host: smtp.example.com, port: 465, tls: implicit }",
            "smtp: { port: 465, tls: implicit }")
          config = Loader.from_content(yaml)
          account = config.channels.email.try(&.accounts.first?)
          account.try(&.smtp).try(&.host).should be_nil
          account.try(&.platform).should eq("imap.example.com")
        end
        it "parses a valid config into typed objects" do
          config = Loader.from_content(VALID_YAML)
          account = config.channels.email.try(&.accounts.first?)
          account.try(&.id).should eq("personal-mailbox")
          account.try(&.platform).should eq("imap.example.com")
          account.try(&.receive).should eq("imap-idle")
          account.try(&.smtp).try(&.host).should eq("smtp.example.com")
          account.try(&.smtp).try(&.port).should eq(465)
          account.try(&.credentials["password"]).should eq("secret")
          config.agents["main"].model.should eq("deepseek/chat")
          config.agents["main"].memory.try(&.window).should eq(50)
          config.bindings.first.agent.should eq("main")
          config.gateway.http.try(&.port).should eq(18790)
        end

        it "accepts port 0 as OS-assigned for gateway http and ipc (spec/并行实例)" do
          yaml = VALID_YAML
            .sub("port: 18790", "port: 0")
            .sub("port: 18791", "port: 0")
          config = Loader.from_content(yaml)
          config.gateway.http.try(&.port).should eq(0)
          config.gateway.ipc.port.should eq(0)
        end

        it "reports line numbers for broken YAML" do
          broken = "channels:\n  email:\n   accounts: [oops\n"
          expect_raises(ConfigError, /line \d+/) do
            Loader.from_content(broken)
          end
        end

        it "collects readable validation errors" do
          yaml = <<-YAML
            channels:
              email:
                accounts:
                  - id: ""
                    receive: imap-idle
                  - id: broken
                    platform: imap.example.com
                    receive: pigeon
            agents: {}
            bindings:
              - { channel: pigeon, account: "nope", agent: ghost }
              - { channel: email, account: ghost-mailbox, agent: main }
            gateway:
              http: { port: 99999, auth: open }
            YAML
          errors = begin
            Loader.from_content(yaml)
            [] of String
          rescue ex : Sebas::Platform::Config::ValidationError
            ex.errors
          end
          joined = errors.join("\n")
          joined.should contain("channels.email.accounts[0].id must not be empty")
          joined.should contain("accounts[0].platform (IMAP host) is required")
          joined.should contain("accounts[0].credentials.user is required")
          joined.should contain("accounts[1].receive must be imap-idle")
          joined.should contain("channel 'pigeon' is not a known channel")
          joined.should contain("agent 'ghost' references an undefined agent")
          joined.should contain("account 'ghost-mailbox' does not exist")
          joined.should contain("gateway.http.port must be 0..65535")
          joined.should contain("gateway.http.auth must be token, password or tailscale")
        end

        it "generates a default main agent from the declared provider when agents is omitted" do
          config = Loader.from_content("providers:\n  deepseek:\n    api_key: sk-test\n")
          config.agents.size.should eq(1)
          main = config.agents["main"]
          main.provider.should eq("deepseek")
          main.model.should eq("deepseek-chat")
        end

        it "generates a default main agent for explicit agents: {} using the provider default model" do
          yaml = <<-YAML
            providers:
              openai:
                api_key: sk-test
            agents: {}
            YAML
          config = Loader.from_content(yaml)
          config.agents.size.should eq(1)
          config.agents["main"].provider.should eq("openai")
          config.agents["main"].model.should eq("gpt-4o-mini")
        end

        it "uses the sole custom provider and its first extra model as the default agent" do
          yaml = <<-YAML
            providers:
              relay:
                base_url: https://relay.example.com/v1
                api_key: sk-test
                extra_models: [relay-large, relay-small]
            YAML
          config = Loader.from_content(yaml)
          config.agents["main"].provider.should eq("relay")
          config.agents["main"].model.should eq("relay-large")
        end

        it "uses the legacy deepseek model form when no provider is declared" do
          config = Loader.from_content("gateway: {}\n")
          config.agents.size.should eq(1)
          config.agents["main"].provider.should be_nil
          config.agents["main"].model.should eq("deepseek/deepseek-chat")
        end

        it "does not add a default agent when agents were explicitly defined" do
          config = Loader.from_content("agents:\n  worker: { model: m }\n")
          config.agents.keys.should eq(["worker"])
          config.agents.has_key?("main").should be_false
        end

        it "validates gateway.collaboration.max_hops and defaults to 4 (#185 WP1)" do
          Loader.from_content(VALID_YAML).gateway.collaboration.max_hops.should eq(4)

          yaml = VALID_YAML.sub("gateway:\n", "gateway:\n  collaboration: { max_hops: 0 }\n")
          errors = begin
            Loader.from_content(yaml)
            [] of String
          rescue ex : Sebas::Platform::Config::ValidationError
            ex.errors
          end
          errors.join("\n").should contain("gateway.collaboration.max_hops must be >= 1")
        end

        it "detects duplicate account ids within a channel" do
          yaml = <<-YAML
            channels:
              email:
                accounts:
                  - id: dup
                    platform: imap.example.com
                    receive: imap-idle
                    credentials: { user: u, password: p }
                  - id: dup
                    platform: imap.example.com
                    receive: imap-idle
                    credentials: { user: u, password: p }
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /duplicates an earlier account id/) do
            Loader.from_content(yaml)
          end
        end

        it "expands ${VAR} environment references" do
          ENV["SEBAS_SPEC_TOKEN"] = "tok-123"
          config = Loader.from_content("agents:\n  main:\n    model: m\n    api_key: ${SEBAS_SPEC_TOKEN}\n")
          config.agents["main"].api_key.should eq("tok-123")
          ENV.delete("SEBAS_SPEC_TOKEN")
        end

        it "keeps missing env references verbatim and fails readable" do
          yaml = "agents:\n  main:\n    model: m\nbindings:\n  - { channel: email, agent: main }\n"
          config = Loader.from_content(yaml)
          config.channels.email.should be_nil
          config.bindings.first.account.should be_nil
        end

        it "unresolved ${VAR} placeholders fail closed with the variable name (#223)" do
          yaml = <<-YAML
            providers:
              relay:
                api_key: ${SEBAS_SPEC_UNSET_KEY}
                base_url: https://relay.example.com/v1
            agents:
              main: { provider: relay, model: m }
            YAML
          ex = expect_raises(ValidationError) { Loader.from_content(yaml) }
          ex.errors.join("\n").should contain("unresolved environment reference(s): SEBAS_SPEC_UNSET_KEY")
          ex.errors.join("\n").should_not contain("${SEBAS_SPEC_UNSET_KEY}")
        end

        it "placeholder mentioned only in a comment does not block startup (#223)" do
          yaml = <<-YAML
            # 敏感值经 ${ENV} 展开；这行是注释
            providers:
              relay:
                api_key: real-key
                base_url: https://relay.example.com/v1
            agents:
              main: { provider: relay, model: m }
            YAML
          config = Loader.from_content(yaml)
          config.providers["relay"].api_key.should eq("real-key")
        end

        it "placeholder in a value still fails closed when only a longer name is set (#223)" do
          ENV["SEBAS_SPEC_FOO_EXTRA"] = "x"
          begin
            yaml = "providers:\n  relay:\n    api_key: $SEBAS_SPEC_FOO\n    base_url: https://relay.example.com/v1\nagents:\n  main: { provider: relay, model: m }\n"
            ex = expect_raises(ValidationError) { Loader.from_content(yaml) }
            ex.errors.join("\n").should contain("unresolved environment reference(s): SEBAS_SPEC_FOO")
          ensure
            ENV.delete("SEBAS_SPEC_FOO_EXTRA")
          end
        end

        it "env_lookup overrides process ENV for hot-reload candidate layers (#223)" do
          ENV["SEBAS_SPEC_LOOKUP_KEY"] = "from-process"
          begin
            yaml = "providers:\n  relay:\n    api_key: ${SEBAS_SPEC_LOOKUP_KEY}\n    base_url: https://relay.example.com/v1\nagents:\n  main: { provider: relay, model: m }\n"
            config = Loader.from_content(yaml)
            config.providers["relay"].api_key.should eq("from-process")
            # 候选 .env 层（真实 ENV 优先）应完全不看进程里的同名值
            candidate = Loader.from_content(yaml,
              env_lookup: ->(key : String) { key == "SEBAS_SPEC_LOOKUP_KEY" ? "from-dotenv" : nil })
            candidate.providers["relay"].api_key.should eq("from-dotenv")
          ensure
            ENV.delete("SEBAS_SPEC_LOOKUP_KEY")
          end
        end

        it "accepts wecom and lark accounts through the macro-generated wrappers" do
          yaml = <<-YAML
            channels:
              wecom:
                accounts:
                  - id: company-a
                    mode: aibot-longconn
                    credentials: { corpid: c1, aibot_secret: s1 }
              lark:
                accounts:
                  - id: feishu-main
                    platform: feishu.cn
                    receive: ws-longconn
                    credentials: { app_id: a1, app_secret: s2 }
            agents:
              main: { model: deepseek/chat }
            YAML
          config = Loader.from_content(yaml)
          config.channels.wecom.try(&.accounts.first.mode).should eq("aibot-longconn")
          config.channels.lark.try(&.accounts.first.platform).should eq("feishu.cn")
          Loader.validate(config).should be_empty
        end

        # M8.1-WP2 #232：app-callback 出站要 gettoken（corpid+secret），缺 secret
        # 装配期 fail-loud；api_base_url 可配（反代/测试 mock）。
        it "rejects app-callback wecom without secret and accepts api_base_url" do
          missing = <<-YAML
            channels:
              wecom:
                accounts:
                  - id: company-a
                    mode: app-callback
                    callback_path: /msg
                    credentials: { corpid: c1, agentid: 1000002, token: t1, aes_key: abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq }
            agents:
              main: { model: deepseek/chat }
            YAML
          ex = expect_raises(ValidationError) { Loader.from_content(missing) }
          ex.errors.join("\n").should contain("channels.wecom.accounts[0].credentials.secret is required for app-callback")

          full = <<-YAML
            channels:
              wecom:
                accounts:
                  - id: company-a
                    mode: app-callback
                    callback_path: /msg
                    api_base_url: http://127.0.0.1:18080
                    credentials: { corpid: c1, agentid: 1000002, token: t1, aes_key: abcdefghijklmnopqrstuvwxyzabcdefghijklmnopq, secret: s1 }
            agents:
              main: { model: deepseek/chat }
            YAML
          full_config = Loader.from_content(full)
          Loader.validate(full_config).should be_empty
          full_config.channels.wecom.try(&.accounts.first.api_base_url).should eq("http://127.0.0.1:18080")
        end

        # M3-WP7 扩展点定稿（m8 提案 §4.1）：telegram schema/绑定校验先行，
        # 适配器接线属 M8.1-WP3。
        it "accepts a telegram account with bot_token and optional api_base_url" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: personal-bot
                    bot_token: "123456:ABC-def"
                    api_base_url: "https://tg.internal.example"
                    token_ref: "keyring://sebas/telegram/personal-bot"
            agents:
              main: { model: deepseek/chat }
            YAML
          config = Loader.from_content(yaml)
          account = config.channels.telegram.try(&.accounts.first)
          account.try(&.bot_token).should eq("123456:ABC-def")
          account.try(&.api_base_url).should eq("https://tg.internal.example")
          account.try(&.token_ref).should eq("keyring://sebas/telegram/personal-bot")
          Loader.validate(config).should be_empty
        end

        # M10.2-WP6 #880 凭据三形态：缺键不再是 YAML 解析错误（直接字段改可缺省），
        # 三形态全缺在校验期拒绝；错误口径与 credentials/credential_refs 渠道一致。
        it "rejects a telegram account with no bot_token in any form (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: broken-bot
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /bot_token is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects a telegram account with blank bot_token in every form (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: broken-bot
                    bot_token: "   "
                    credentials:
                      bot_token: ""
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /bot_token is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects manager_bot with empty token_ref (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                manager_bot:
                  token_ref: ""
                  owner_user_id: 42
                accounts:
                  - id: main
                    bot_token: "123456:ABC"
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /manager_bot.token_ref must not be empty/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects manager_bot without owner_user_id (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                manager_bot:
                  token_ref: "keyring:telegram/__manager__/bot_token"
                accounts:
                  - id: main
                    bot_token: "123456:ABC"
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /owner_user_id is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects manager_bot reusing an account credential pointer (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                manager_bot:
                  token_ref: "keyring:telegram/main/bot_token"
                  owner_user_id: 42
                accounts:
                  - id: main
                    credential_refs:
                      bot_token: "keyring:telegram/main/bot_token"
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /manager token/) do
            Loader.from_content(yaml)
          end
        end

        it "accepts manager_bot with token_ref and owner_user_id (M10.2-WP6 #880)" do
          yaml = <<-YAML
            channels:
              telegram:
                manager_bot:
                  token_ref: "keyring:telegram/__manager__/bot_token"
                  owner_user_id: 123456789
                accounts:
                  - id: main
                    bot_username: sebas_main_bot
                    credential_refs:
                      bot_token: "keyring:telegram/main/bot_token"
            agents:
              main: { model: deepseek/chat }
            YAML
          config = Loader.from_content(yaml)
          manager = config.channels.telegram.try(&.manager_bot)
          manager.should_not be_nil
          manager.try(&.token_ref).should eq("keyring:telegram/__manager__/bot_token")
          manager.try(&.owner_user_id).should eq(123456789)
        end

        it "rejects a telegram account with empty api_base_url" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: broken-bot
                    bot_token: "123456:ABC"
                    api_base_url: ""
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /api_base_url must not be empty/) do
            Loader.from_content(yaml)
          end
        end

        it "routes bindings to telegram accounts" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: personal-bot
                    bot_token: "123456:ABC"
            agents:
              main: { model: deepseek/chat }
            bindings:
              - { channel: telegram, account: personal-bot, agent: main }
            YAML
          config = Loader.from_content(yaml)
          config.channels.account_ids("telegram").should eq(["personal-bot"])
          Loader.validate(config).should be_empty
        end

        it "rejects a binding to an unknown telegram account" do
          yaml = <<-YAML
            channels:
              telegram:
                accounts:
                  - id: personal-bot
                    bot_token: "123456:ABC"
            agents:
              main: { model: deepseek/chat }
            bindings:
              - { channel: telegram, account: nope-bot, agent: main }
            YAML
          expect_raises(ValidationError, /does not exist in channel 'telegram'/) do
            Loader.from_content(yaml)
          end
        end

        # M8.1-WP1 扩展点定稿（#235，m8 提案 §5.7）：Slack 双 token 命名凭据集，
        # app_token + bot_token 都必填；单 token 字段不提供（顶破双 token 假设）。
        it "accepts a slack account with named credential set (app_token + bot_token)" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: team-a
                    credentials:
                      app_token: "xapp-1-A123"
                      bot_token: "xoxb-1-B456"
            agents:
              main: { model: deepseek/chat }
            bindings:
              - { channel: slack, account: team-a, agent: main }
            YAML
          config = Loader.from_content(yaml)
          account = config.channels.slack.try(&.accounts.first)
          account.try(&.credentials["app_token"]).should eq("xapp-1-A123")
          account.try(&.credentials["bot_token"]).should eq("xoxb-1-B456")
          config.channels.account_ids("slack").should eq(["team-a"])
          Loader.validate(config).should be_empty
        end

        it "accepts slack credential_refs as named credential set" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: team-a
                    credential_refs:
                      app_token: "keyring:slack/team-a/app_token"
                      bot_token: "keyring:slack/team-a/bot_token"
            agents:
              main: { model: deepseek/chat }
            YAML
          config = Loader.from_content(yaml)
          Loader.validate(config).should be_empty
        end

        it "rejects a slack account missing bot_token" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: broken
                    credentials:
                      app_token: "xapp-1-A123"
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /credentials\.bot_token is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects a slack account missing app_token" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: broken
                    credentials:
                      bot_token: "xoxb-1-B456"
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /credentials\.app_token is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects a slack account with blank bot_token" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: broken
                    credentials:
                      app_token: "xapp-1-A123"
                      bot_token: "   "
            agents:
              main: { model: deepseek/chat }
            YAML
          expect_raises(ValidationError, /credentials\.bot_token is required/) do
            Loader.from_content(yaml)
          end
        end

        it "rejects a binding to an unknown slack account" do
          yaml = <<-YAML
            channels:
              slack:
                accounts:
                  - id: team-a
                    credentials:
                      app_token: "xapp-1-A123"
                      bot_token: "xoxb-1-B456"
            agents:
              main: { model: deepseek/chat }
            bindings:
              - { channel: slack, account: nope-team, agent: main }
            YAML
          expect_raises(ValidationError, /does not exist in channel 'slack'/) do
            Loader.from_content(yaml)
          end
        end

        it "loads from a file and rejects a missing path" do
          path = Path[Dir.tempdir, "sebas-spec-config.yaml"]
          File.write(path, VALID_YAML)
          config = Loader.load(path)
          config.agents.size.should eq(1)
          File.delete(path)
          expect_raises(ConfigError, /not found/) do
            Loader.load(path)
          end
        end

        describe "provider 层（#214）" do
          it "解析 providers 映射与 agents.<name>.provider 引用" do
            yaml = <<-YAML
              providers:
                deepseek:
                  api_key: sk-shared
                  base_url: https://api.deepseek.com
                  protocol: openai-compatible
                anthropic-p:
                  base_url: https://api.anthropic.com/v1
                  protocol: anthropic
              agents:
                main:
                  provider: deepseek
                  model: deepseek-chat
                work:
                  provider: anthropic-p
                  model: claude-sonnet-4
              YAML
            config = Loader.from_content(yaml)
            config.providers["deepseek"].api_key.should eq("sk-shared")
            config.providers["deepseek"].base_url.should eq("https://api.deepseek.com")
            config.providers["deepseek"].protocol.should eq("openai-compatible")
            config.providers["anthropic-p"].protocol.should eq("anthropic")
            config.agents["main"].provider.should eq("deepseek")
            config.agents["main"].model.should eq("deepseek-chat")
            Loader.validate(config).should be_empty
            Loader.migration_hints(config).should be_empty
          end

          it "base_url 缺省时须规格表可解析：已知厂商回退合法，未知厂商 fail-closed（CodeRabbit：防 reload 半应用态）" do
            # 已知厂商缺省 base_url：规格表兜底，合法
            config = Loader.from_content(<<-YAML
              providers:
                deepseek:
                  api_key: k
              agents:
                main: { provider: deepseek, model: deepseek-chat }
              YAML
            )
            Loader.validate(config).should be_empty

            # 未知厂商缺省 base_url：装配期必然抛 ProviderResolveError，校验期拒绝
            bad = <<-YAML
              providers:
                custom-relay:
                  api_key: k
              agents:
                main: { provider: custom-relay, model: m1 }
              YAML
            expect_raises(ValidationError, /base_url missing and 'custom-relay' is not a known vendor/) do
              Loader.from_content(bad)
            end
          end

          it "protocol 默认 openai-compatible，非法值 fail-closed" do
            config = Loader.from_content(<<-YAML
              providers:
                p1:
                  api_key: k
                  base_url: https://api.example.com
              agents:
                main: { provider: p1, model: m1 }
              YAML
            )
            config.providers["p1"].protocol.should eq("openai-compatible")
            config.providers["p1"].allow_insecure_http?.should be_false

            bad = <<-YAML
              providers:
                p1:
                  api_key: k
                  base_url: https://api.example.com
                  protocol: pigeon
              agents:
                main: { provider: p1, model: m1 }
              YAML
            expect_raises(ValidationError, /protocol must be openai-compatible or anthropic/) do
              Loader.from_content(bad)
            end
          end

          it "allow_insecure_http 显式开启后解析为 true（默认 false）" do
            config = Loader.from_content(<<-YAML
              providers:
                relay:
                  api_key: k
                  base_url: http://relay.example.com/v1
                  allow_insecure_http: true
              agents:
                main: { provider: relay, model: m1 }
              YAML
            )
            config.providers["relay"].allow_insecure_http?.should be_true
            Loader.validate(config).should be_empty
          end

          it "agent.provider 悬空引用与 provider/provider_ref 冲突 fail-closed" do
            dangling = <<-YAML
              providers: {}
              agents:
                main: { provider: ghost, model: m }
              YAML
            errors = begin
              Loader.from_content(dangling)
              [] of String
            rescue ex : Sebas::Platform::Config::ValidationError
              ex.errors
            end
            errors.join("\n").should contain("agents.main.provider 'ghost' references an undefined providers entry")

            conflict = <<-YAML
              providers:
                p1:
                  base_url: https://a.example.com
                p2:
                  base_url: https://b.example.com
              agents:
                main: { provider: p1, provider_ref: p2, model: m }
              YAML
            expect_raises(ValidationError, /provider \('p1'\) and provider_ref \('p2'\) disagree/) do
              Loader.from_content(conflict)
            end
          end

          it "解析有界重试与同/跨 provider 备用模型，缺省保持兼容" do
            config = Loader.from_content(<<-YAML
              providers:
                deepseek:
                  api_key: k
                anthropic:
                  api_key: a
              agents:
                main:
                  provider: deepseek
                  model: deepseek-chat
                  retry: { max_attempts: 2, initial_delay_ms: 50, max_delay_ms: 1000 }
                  fallbacks:
                    - { model: deepseek-reasoner }
                    - { provider: anthropic, model: claude-sonnet-4 }
              YAML
            )
            agent = config.agents["main"]
            agent.retry.max_attempts.should eq(2)
            agent.retry.initial_delay_ms.should eq(50)
            agent.fallbacks.size.should eq(2)
            agent.fallbacks[0].provider.should be_nil
            agent.fallbacks[1].provider.should eq("anthropic")
            Loader.validate(config).should be_empty

            default_agent = Loader.from_content(VALID_YAML).agents["main"]
            default_agent.retry.max_attempts.should eq(3)
            default_agent.fallbacks.should be_empty
          end

          it "重试预算、空模型、重复候选和悬空备用 provider 均 fail-closed" do
            yaml = <<-YAML
              providers:
                deepseek: { api_key: k }
              agents:
                main:
                  provider: deepseek
                  model: deepseek-chat
                  retry: { max_attempts: 0, initial_delay_ms: 2000, max_delay_ms: 1000 }
                  fallbacks:
                    - { model: "" }
                    - { model: deepseek-chat }
                    - { provider: ghost, model: other }
              YAML
            errors = begin
              Loader.from_content(yaml)
              [] of String
            rescue ex : ValidationError
              ex.errors
            end
            joined = errors.join("\n")
            joined.should contain("retry.max_attempts must be 1..10")
            joined.should contain("initial_delay_ms must not exceed max_delay_ms")
            joined.should contain("fallbacks[0].model must not be empty")
            joined.should contain("fallbacks[1] duplicates the primary or an earlier fallback")
            joined.should contain("fallbacks[2].provider 'ghost' references an undefined providers entry")
          end

          it "旧配置给出可读迁移指引且不拒绝加载（过渡支持）" do
            legacy = Loader.from_content(VALID_YAML) # model: deepseek/chat + api_key
            legacy.agents["main"].model.should eq("deepseek/chat")

            hints = Loader.migration_hints(legacy)
            joined = hints.join("\n")
            joined.should contain("agents.main.model 'deepseek/chat' encodes the vendor as a prefix (legacy)")
            joined.should contain("providers.deepseek")
            joined.should contain("agents.main.api_key is deprecated: move it to providers.<name>.api_key")

            # provider_ref 旧写法单独指引
            ref_hints = Loader.migration_hints(Loader.from_content("agents:\n  main: { model: deepseek/chat, provider_ref: deepseek }\n"))
            ref_hints.join("\n").should contain("agents.main.provider_ref is deprecated")

            # 新形状：无指引
            Loader.migration_hints(Loader.from_content(<<-YAML
              providers:
                deepseek:
                  api_key: k
                  base_url: https://api.deepseek.com
              agents:
                main: { provider: deepseek, model: deepseek-chat }
              YAML
            )).should be_empty
          end
        end
      end
    end
  end
end

def agent_yaml(category : String?, tags : Array(String)) : String
  lines = ["agents:", "  main:", "    model: deepseek/chat"]
  lines << "    category: #{category}" if category
  lines << "    tags: [#{tags.join(", ")}]" unless tags.empty?
  lines << "bindings: []"
  lines << "gateway:"
  lines << "  http: { bind: 127.0.0.1, port: 18790, auth: token }"
  lines << "  ipc: { mode: auto, port: 18791 }"
  lines << "  data_dir: data"
  lines.join("\n") + "\n"
end

def validation_errors(yaml : String) : Array(String)
  Sebas::Platform::Config::Loader.from_content(yaml)
  [] of String
rescue ex : Sebas::Platform::Config::ValidationError
  ex.errors
end

describe "agent category/tags (M4x-WP1, #147)" do
  it "parses category and tags; defaults are nil / empty array" do
    config = Sebas::Platform::Config::Loader.from_content(agent_yaml(nil, [] of String))
    config.agents["main"].category.should be_nil
    config.agents["main"].tags.should eq([] of String)
    Sebas::Platform::Config::Loader.validate(config).should be_empty

    tagged = Sebas::Platform::Config::Loader.from_content(agent_yaml("worker", ["alpha", "beta-2"]))
    tagged.agents["main"].category.should eq("worker")
    tagged.agents["main"].tags.should eq(["alpha", "beta-2"])
    Sebas::Platform::Config::Loader.validate(tagged).should be_empty
  end

  it "rejects invalid category with agents.<name>.category message" do
    errors = validation_errors(agent_yaml("Worker_1", [] of String))
    errors.join("\n").should contain(
      "agents.main.category must be lowercase [a-z0-9][a-z0-9-]* of 1..64 chars (got 'Worker_1')")
  end

  it "rejects invalid tag entry with agents.<name>.tags[i] message" do
    errors = validation_errors(agent_yaml(nil, ["ok-tag", "-bad"]))
    joined = errors.join("\n")
    joined.should contain(
      "agents.main.tags[1] must be lowercase [a-z0-9][a-z0-9-]* of 1..64 chars (got '-bad')")
    joined.should_not contain("tags[0]")
  end

  it "rejects duplicate tags without silent dedup" do
    errors = validation_errors(agent_yaml(nil, ["dup", "dup"]))
    errors.join("\n").should contain("agents.main.tags[1] 'dup' duplicates an earlier tag")
  end

  it "rejects overlong category beyond 64 chars" do
    errors = validation_errors(agent_yaml("a" * 65, [] of String))
    errors.join("\n").should contain("agents.main.category must be lowercase")
  end
end

describe "agent category/tags trailing newline (M4x-WP1 review)" do
  it "rejects values with trailing newline (PCRE2 $ pitfall, strict Az anchoring)" do
    yaml = <<-YAML
      agents:
        main:
          model: deepseek/chat
          category: |
            worker
      bindings: []
      gateway:
        http: { bind: 127.0.0.1, port: 18790, auth: token }
        ipc: { mode: auto, port: 18791 }
        data_dir: data
      YAML
    errors = begin
      Sebas::Platform::Config::Loader.from_content(yaml)
      [] of String
    rescue ex : Sebas::Platform::Config::ValidationError
      ex.errors
    end
    errors.join("\n").should contain("agents.main.category must be lowercase")
  end
end

GROUP_BINDING_BASE_YAML = <<-YAML
  channels:
    lark:
      accounts:
        - id: lark-a
          allow_missing_credentials: true
          platform: feishu.cn
          receive: ws-longconn
          credentials: { app_id: a1 }
  agents:
    main: { model: fake/chat }
    group: { model: fake/chat }
    other: { model: fake/chat }
  bindings:
  BINDINGS
  gateway:
    http: { bind: 127.0.0.1, port: 0 }
  YAML

describe "group explicit binding exclusivity (#928)" do
  it "allows a dedicated group agent alongside wildcard and explicit p2p bindings for another agent" do
    bindings = [
      %(- { channel: lark, account: lark-a, peer: "oc_team", agent: group }),
      %(- { channel: lark, account: "*", peer: "*", agent: main }),
      %(- { channel: lark, account: lark-a, peer: "ou_alice", agent: main }),
    ].join("\n")
    config = Sebas::Platform::Config::Loader.from_content(
      GROUP_BINDING_BASE_YAML.sub("BINDINGS", bindings))
    config.bindings.size.should eq(3)
  end

  it "rejects a group binding and a wildcard binding for the same agent" do
    bindings = [
      %(- { channel: lark, account: lark-a, peer: "oc_team", agent: main }),
      %(- { channel: lark, account: "*", peer: "*", agent: main }),
    ].join("\n")
    errors = validation_errors(GROUP_BINDING_BASE_YAML.sub("BINDINGS", bindings))
    joined = errors.join("\n")
    joined.should contain("bindings[0] (lark/oc_team -> main) conflicts with bindings[1] (lark/* -> main)")
    joined.should contain("a group explicit binding must be the agent's only binding")
  end

  it "rejects a group binding and an explicit p2p binding for the same agent" do
    bindings = [
      %(- { channel: lark, account: lark-a, peer: "oc_team", agent: main }),
      %(- { channel: lark, account: lark-a, peer: "ou_alice", agent: main }),
    ].join("\n")
    joined = validation_errors(GROUP_BINDING_BASE_YAML.sub("BINDINGS", bindings)).join("\n")
    joined.should contain("bindings[0] (lark/oc_team -> main) conflicts with bindings[1] (lark/ou_alice -> main)")
    joined.should contain("a group explicit binding must be the agent's only binding")
  end

  it "rejects two group explicit bindings for the same agent and reports the pair once" do
    bindings = [
      %(- { channel: lark, account: lark-a, peer: "oc_one", agent: main }),
      %(- { channel: lark, account: lark-a, peer: "oc_two", agent: main }),
    ].join("\n")
    errors = validation_errors(GROUP_BINDING_BASE_YAML.sub("BINDINGS", bindings))
    errors.size.should eq(1)
    errors.first.should contain("bindings[0] (lark/oc_one -> main) conflicts with bindings[1] (lark/oc_two -> main)")
  end
end
