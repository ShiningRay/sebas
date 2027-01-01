# spec-external-ok: 仅在临时目录读写本地配置/记忆/技能，外部渠道用本地假 SMTP
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/email/adapter"
require "../../../src/agents/identity_prompt"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

class IdentityRecordingProvider < ::Sebas::Providers::Provider
  getter seen : Array(Array(::Sebas::Providers::Message))

  def initialize(@script : String = "ok")
    super("fake/identity")
    @seen = [] of Array(::Sebas::Providers::Message)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    ::Sebas::Providers::Completion.new(@script, nil)
  end
end

def idp_home(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-identity-e2e", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def idp_config(identity_yaml : String = "", memory_yaml : String = "",
               agent_name : String = "main", agent_lines : Array(String) = [] of String,
               bind_agent : String? = nil) : ::Sebas::Platform::Config::Config
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
  ]
  # memory_yaml 是 gateway 子键（随基础块绑定 ipc port 0），必须紧随 gateway 块、
  # 先于 identity_yaml；放到顶层会重复 gateway: 键整块覆盖（ipc 回落默认 18791，
  # 撞开发机常驻 gateway）。
  lines << memory_yaml unless memory_yaml.empty?
  lines << identity_yaml unless identity_yaml.empty?
  lines += [
    "channels:",
    "  email:",
    "    accounts:",
    "      - id: test-acc",
    "        platform: 127.0.0.1",
    "        receive: imap-idle",
    "        smtp: { port: 2525, tls: none }",
    "        credentials: { user: me@example.com, password: p }",
    "agents:",
    "  #{agent_name}:",
  ]
  agent_lines.each { |line| lines << "    #{line}" }
  lines << "    model: deepseek/deepseek-chat" unless agent_lines.any?(&.starts_with?("model:"))
  lines += [
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: #{bind_agent || agent_name} }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def idp_write_memory(dir : Path, agent_name : String = "main",
                     soul : String? = nil, memory : String? = nil, user : String? = nil) : Nil
  base = dir / "agents" / agent_name
  Dir.mkdir_p(base)
  File.write(base / "SOUL.md", soul) if soul
  File.write(base / "MEMORY.md", memory) if memory
  File.write(base / "USER.md", user) if user
end

def idp_write_skill(home : Path, name : String, description : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{description}\n---\n\nBODY NOT INJECTED\n")
end

def idp_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                provider : IdentityRecordingProvider, home : Path) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
  previous = ENV["SEBAS_HOME"]?
  ENV["SEBAS_HOME"] = home.to_s
  gateway = begin
    ::Sebas::Platform::CLI::Gateway.new(config, dir) do |_agent, _key|
      provider.as(::Sebas::Providers::Provider)
    end
  ensure
    if previous
      ENV["SEBAS_HOME"] = previous
    else
      ENV.delete("SEBAS_HOME")
    end
  end
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"))
  gateway.run
  {gateway, smtp}
end

def idp_send(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
             text : String = "hello", peer : String = "alice@example.com") : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, text))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
end

module Sebas
  describe "身份块 turn 注入端到端（M11.8-WP1 #1215，契约 agent-identity-prompt.md §6 / §10 E5–E7）" do
    it "E5 身份块为 system 首段，顺序为身份 → SOUL → MEMORY → USER → 技能 → 工具协议 → 前台转介" do
      dir = idp_home("order")
      home = idp_home("order-home")
      idp_write_memory(dir, "reception", "soul-idp", "memory-idp", "user-idp")
      idp_write_skill(home, "deploy", "deploy skill")
      provider = IdentityRecordingProvider.new
      config = idp_config(agent_name: "reception", agent_lines: [
        "display_name: Front Desk",
        "skills: [deploy]",
      ], bind_agent: "reception")
      gateway, smtp = idp_gateway(config, dir, provider, home)
      begin
        idp_send(gateway, "idp-e5")
        provider.seen.size.should eq(1)
        system = provider.seen.first.first
        system.role.should eq("system")
        content = system.content
        content.should start_with("## Identity and environment\n\n")
        content.should contain("- Agent: reception (Front Desk)")
        content.should contain("- Product: Sebas #{Sebas.version_string}")
        content.should contain("- Model: deepseek-chat")
        content.should contain("- Provider: deepseek")
        content.should contain("- Platform: #{Agents::IdentityPrompt.platform_name}")
        content.should contain("- Channel: email")
        content.should match(/- Date: \d{4}-\d{2}-\d{2}/)
        content.should contain("- Agent: reception (Front Desk)")
        content.should_not contain("alice@example.com")
        content.should_not contain("127.0.0.1")
        content.should_not contain("sk-")

        identity_i = content.index!("## Identity and environment")
        soul_i = content.index!("## SOUL")
        memory_i = content.index!("## MEMORY")
        user_i = content.index!("## USER")
        skill_i = content.index!("- deploy:")
        tool_i = content.index!("You can call tools.")
        referral_i = content.index!(Agents::Reception.referral_prompt)
        identity_i.should be < soul_i
        soul_i.should be < memory_i
        memory_i.should be < user_i
        user_i.should be < skill_i
        skill_i.should be < tool_i
        tool_i.should be < referral_i
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
      end
    end

    it "E6 model/provider 取生效 Resolution；fallback 候选改写 Model/Provider 行" do
      dir = idp_home("resolve")
      home = idp_home("resolve-home")
      provider = IdentityRecordingProvider.new
      config = Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          http: { port: 0 }
          ipc: { port: 0 }
        providers:
          custom:
            base_url: https://api.example.invalid/v1
            protocol: openai-compatible
        channels:
          email:
            accounts:
              - id: test-acc
                platform: 127.0.0.1
                receive: imap-idle
                smtp: { port: 2525, tls: none }
                credentials: { user: me@example.com, password: p }
        agents:
          main:
            provider: custom
            model: custom/my-model
            display_name: Resolver
        bindings:
          - { channel: email, account: test-acc, peer: "*", agent: main }
        YAML
      gateway, smtp = idp_gateway(config, dir, provider, home)
      begin
        idp_send(gateway, "idp-e6")
        content = provider.seen.first.first.content
        content.should contain("- Model: my-model")
        content.should contain("- Provider: custom")

        primary = Agents::IdentityFacts.from_config(
          config.agents["main"], Providers::Resolution.new("custom", "my-model", "", "openai", nil),
          agent_id: "main", clock: Time.utc(2026, 12, 23, 12, 31, 0), platform: "linux")
        primary_text = Agents::IdentityPrompt.build(primary)
        inner = IdentityRecordingProvider.new
        candidate = Platform::CLI::IdentityCandidateProvider.new(
          inner, Providers::Resolution.new("backup", "backup-model", "", "openai", nil))
        candidate.complete([Providers::Message.new("system", primary_text), Providers::Message.new("user", "hi")])
        fallback_text = inner.seen.first.first.content
        fallback_text.should contain("- Model: backup-model")
        fallback_text.should contain("- Provider: backup")
        fallback_text.should contain("- Agent: main (Resolver)")
        fallback_text.should_not contain("my-model")
        fallback_text.should_not contain("Provider: custom")
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
      end
    end

    it "E7 开关短路与解耦：关闭 identity 时无身份段且既有段逐字节不变；per-agent 覆盖生效" do
      dir = idp_home("off")
      home = idp_home("off-home")
      idp_write_memory(dir, "main", "soul-off", "memory-off", "user-off")
      provider = IdentityRecordingProvider.new
      config = idp_config(identity_yaml: "identity:\n  inject: { enabled: false }")
      gateway, smtp = idp_gateway(config, dir, provider, home)
      begin
        idp_send(gateway, "idp-e7-off")
        content = provider.seen.first.first.content
        content.should_not contain("## Identity and environment")
        content.should start_with("## SOUL\n\nsoul-off")
        content.should contain("## SOUL\n\nsoul-off\n\n## MEMORY\n\nmemory-off\n\n## USER\n\nuser-off")
        content.should contain("You can call tools.")
        content.should_not contain("alice@example.com")
        # 身份关闭时与"身份功能不存在"的既有组装完全一致：不含身份块，记忆段顺序不变。
        content.index!("## SOUL").should eq(0)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
      end

      # 解耦：identity 开 + memory 关 → 只有身份块；per-agent identity false 覆盖全局 true。
      dir2 = idp_home("decouple")
      home2 = idp_home("decouple-home")
      idp_write_memory(dir2, "main", "soul-dec", "memory-dec", "user-dec")
      provider2 = IdentityRecordingProvider.new
      # memory_yaml 续写基础 gateway 块（不得重复顶层 gateway: 键——重复键整块覆盖
      # 会使 ipc 回落默认 18791，撞开发机常驻 gateway；见 m11_8 夹具同款修法）。
      config2 = idp_config(memory_yaml: "  memory:\n    inject: { enabled: false }")
      gateway2, smtp2 = idp_gateway(config2, dir2, provider2, home2)
      begin
        idp_send(gateway2, "idp-e7-dec")
        content2 = provider2.seen.first.first.content
        content2.should start_with("## Identity and environment")
        content2.should_not contain("## SOUL")
        content2.should contain("You can call tools.")
      ensure
        gateway2.shutdown
        smtp2.close
        FileUtils.rm_rf(dir2)
        FileUtils.rm_rf(home2)
      end

      dir3 = idp_home("override")
      home3 = idp_home("override-home")
      idp_write_memory(dir3, "main", "soul-ov", "memory-ov", "user-ov")
      provider3 = IdentityRecordingProvider.new
      config3 = idp_config(identity_yaml: "identity:\n  inject: { enabled: true }",
        agent_lines: ["display_name: Main", "identity:\n      inject: { enabled: false }"])
      gateway3, smtp3 = idp_gateway(config3, dir3, provider3, home3)
      begin
        idp_send(gateway3, "idp-e7-ov")
        content3 = provider3.seen.first.first.content
        content3.should_not contain("## Identity and environment")
        content3.should start_with("## SOUL\n\nsoul-ov")
      ensure
        gateway3.shutdown
        smtp3.close
        FileUtils.rm_rf(dir3)
        FileUtils.rm_rf(home3)
      end
    end
  end
end
