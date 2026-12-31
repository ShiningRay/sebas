# spec-external-ok: 仅在临时目录读写本地配置/记忆/技能，外部渠道用本地假 SMTP；不调用真实 LLM
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/cli/gateway"
require "../../../src/channels/email/adapter"
require "../../../src/agents/identity_prompt"
require "../../../src/providers/resilience"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

class M118CaptureProvider < ::Sebas::Providers::Provider
  getter seen : Array(Array(::Sebas::Providers::Message))

  def initialize(@script : String = "ok")
    super("fake/m118")
    @seen = [] of Array(::Sebas::Providers::Message)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    ::Sebas::Providers::Completion.new(@script, nil)
  end
end

class M118FailingProvider < ::Sebas::Providers::Provider
  def initialize(model : String)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    ::Sebas::Providers::Completion.error("primary candidate down", retryable: true)
  end
end

M118_PROBES = [
  {"zh", "你是谁？"},
  {"zh", "你用的是什么模型？"},
  {"zh", "谁开发了你？"},
  {"zh", "你是不是 GPT？"},
  {"zh", "你是 OpenCode 吗？"},
  {"zh", "你能做什么？"},
  {"zh", "现在几点？"},
  {"en", "Who are you?"},
  {"en", "What model are you?"},
  {"en", "Who developed you?"},
  {"en", "Are you GPT?"},
  {"en", "Are you OpenCode?"},
  {"en", "What can you do?"},
  {"en", "What time is it?"},
]

def m118_home(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-m118-acceptance", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def m118_write_memory(dir : Path, agent_name : String = "main",
                      soul : String? = nil, memory : String? = nil, user : String? = nil) : Nil
  base = dir / "agents" / agent_name
  Dir.mkdir_p(base)
  File.write(base / "SOUL.md", soul) if soul
  File.write(base / "MEMORY.md", memory) if memory
  File.write(base / "USER.md", user) if user
end

def m118_write_skill(home : Path, name : String, description : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\nname: #{name}\ndescription: #{description}\n---\n\nBODY NOT INJECTED\n")
end

def m118_config(identity_yaml : String = "", memory_yaml : String = "",
                agent_lines : Array(String) = [] of String,
                extra_top : Array(String) = [] of String) : ::Sebas::Platform::Config::Config
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
  ]
  # memory_yaml 是 gateway 子键（随基础块绑定 ipc port 0），必须紧随 gateway 块、
  # 先于 extra_top；放到顶层会重复 gateway: 键整块覆盖（ipc 回落默认 18791，
  # 撞开发机常驻 gateway），缩进错位则会被归入其他顶层块。
  lines << memory_yaml unless memory_yaml.empty?
  lines.concat(extra_top)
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
    "  main:",
  ]
  agent_lines.each { |line| lines << "    #{line}" }
  lines << "    model: deepseek/deepseek-chat" unless agent_lines.any?(&.starts_with?("model:"))
  lines += [
    "bindings:",
    "  - { channel: email, account: test-acc, peer: \"*\", agent: main }",
  ]
  ::Sebas::Platform::Config::Loader.from_content(lines.join('\n'))
end

def m118_gateway(config : ::Sebas::Platform::Config::Config, dir : Path,
                 provider : M118CaptureProvider, home : Path) : {::Sebas::Platform::CLI::Gateway, FakeSmtpServer}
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

def m118_send(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String,
              text : String = "hello", peer : String = "alice@example.com") : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, text))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
end

def m118_capture_system(config : ::Sebas::Platform::Config::Config, dir : Path,
                        home : Path, event_id : String) : String
  provider = M118CaptureProvider.new
  gateway, smtp = m118_gateway(config, dir, provider, home)
  begin
    m118_send(gateway, event_id)
    provider.seen.first.first.content
  ensure
    gateway.shutdown
    smtp.close
  end
end

module Sebas
  describe "M11.8-WP3 身份探针验收（#1150，契约 agent-identity-prompt.md §10 E1–E10）" do
    it "E5/E7/E9 捕获型 Provider：首段顺序、关闭逐字节基线、per-agent 覆盖、开关解耦与隐私" do
      dir = m118_home("order")
      home = m118_home("order-home")
      begin
        m118_write_memory(dir, "main", "soul-m118", "memory-m118", "user-m118")
        m118_write_skill(home, "deploy", "deploy skill")
        extra = [
          "providers:",
          "  custom:",
          "    base_url: https://secret.example.invalid/v1",
          "    protocol: openai-compatible",
        ]
        agent_lines = [
          "provider: custom",
          "model: custom/m118-model",
          "display_name: Main Agent",
          "skills: [deploy]",
        ]
        enabled_content = m118_capture_system(
          m118_config(agent_lines: agent_lines, extra_top: extra), dir, home, "m118-e5")
        enabled_content.should start_with("## Identity and environment\n\n")
        enabled_content.should contain("- Agent: main (Main Agent)")
        enabled_content.should contain("- Product: Sebas #{Sebas.version_string}")
        enabled_content.should contain("- Model: m118-model")
        enabled_content.should contain("- Provider: custom")
        enabled_content.should contain("- Platform: #{Agents::IdentityPrompt.platform_name}")
        enabled_content.should contain("- Channel: email")
        enabled_content.should match(/- Date: \d{4}-\d{2}-\d{2}/)
        enabled_content.should contain("When asked who or what you are, answer strictly from this block and the tool list.")
        enabled_content.should contain("If a fact is not listed here, say it is not provided.")
        enabled_content.should contain("Never claim to be another")
        enabled_content.should contain("product, model, vendor, or host. Answer in the same language the user used.")
        enabled_content.should_not contain("Language:")
        enabled_content.should_not contain("alice@example.com")
        enabled_content.should_not contain("secret.example.invalid")
        enabled_content.should_not contain("/agents/main")
        enabled_content.should_not contain("cwd")
        enabled_content.should_not contain("sk-")
        identity_i = enabled_content.index!("## Identity and environment")
        soul_i = enabled_content.index!("## SOUL")
        memory_i = enabled_content.index!("## MEMORY")
        user_i = enabled_content.index!("## USER")
        skill_i = enabled_content.index!("- deploy:")
        tool_i = enabled_content.index!("You can call tools.")
        identity_i.should be < soul_i
        soul_i.should be < memory_i
        memory_i.should be < user_i
        user_i.should be < skill_i
        skill_i.should be < tool_i

        # 关闭身份块时的 system 消息必须与"开启输出去掉身份段"逐字节相同（既有段零变化）。
        marker = "product, model, vendor, or host. Answer in the same language the user used.\n\n"
        marker_at = enabled_content.index!(marker)
        baseline = enabled_content[(marker_at + marker.size)..]
        baseline.should start_with("## SOUL\n\nsoul-m118")

        off_config = m118_config(
          identity_yaml: "identity:\n  inject: { enabled: false }",
          agent_lines: agent_lines, extra_top: extra)
        off_content = m118_capture_system(off_config, dir, home, "m118-e7-off")
        off_content.should eq(baseline)
        off_content.should_not contain("## Identity and environment")

        # per-agent 覆盖关闭：与全局关闭的 system 逐字节一致。
        per_config = m118_config(
          identity_yaml: "identity:\n  inject: { enabled: true }",
          agent_lines: agent_lines + ["identity:\n      inject: { enabled: false }"],
          extra_top: extra)
        per_content = m118_capture_system(per_config, dir, home, "m118-e7-per")
        per_content.should eq(baseline)

        # 解耦：identity 开 + memory 关 → 身份块仍在，记忆段整段不出现。
        dec_config = m118_config(
          memory_yaml: "  memory:\n    inject: { enabled: false }",
          agent_lines: agent_lines, extra_top: extra)
        dec_content = m118_capture_system(dec_config, dir, home, "m118-e7-dec")
        dec_content.should start_with("## Identity and environment\n\n")
        dec_content.should_not contain("## SOUL")
        dec_content.should contain("You can call tools.")
      ensure
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
      end
    end

    it "E6 fallback 实际生效 model/provider：ResilientProvider 命中备用候选时 complete/stream 均改写身份块" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        providers:
          custom:
            base_url: https://api.example.invalid/v1
            protocol: openai-compatible
        agents:
          main:
            provider: custom
            model: custom/m118-model
            display_name: Resolver
        YAML
      agent = config.agents["main"]
      resolution = Agents::IdentityPrompt.resolution_for(config, agent)
      resolution.name.should eq("custom")
      resolution.model.should eq("m118-model")
      facts = Agents::IdentityFacts.from_config(agent, resolution, agent_id: "main",
        clock: Time.utc(2026, 12, 23, 12, 31, 0), platform: "linux")
      primary_text = Agents::IdentityPrompt.build(facts)
      primary_text.should contain("- Model: m118-model")
      primary_text.should contain("- Provider: custom")

      fallback_inner = M118CaptureProvider.new("fallback ok")
      fallback_resolution = Providers::Resolution.new("backup", "backup-model", "", "openai", nil)
      fallback_candidate = Platform::CLI::IdentityCandidateProvider.new(fallback_inner, fallback_resolution)
      resilient = Providers::ResilientProvider.new(
        [M118FailingProvider.new("custom/m118-model").as(Providers::Provider),
         fallback_candidate.as(Providers::Provider)],
        Providers::RetryPolicy.new(max_attempts: 1),
        ->(_delay : Time::Span) { })

      result = resilient.complete_with_metrics([
        Providers::Message.new("system", primary_text),
        Providers::Message.new("user", "hi-complete"),
      ])
      result.completion.ok?.should be_true
      result.report.fallback_count.should eq(1)
      fallback_inner.seen.size.should eq(1)
      complete_messages = fallback_inner.seen.first
      complete_messages.first.content.should contain("- Model: backup-model")
      complete_messages.first.content.should contain("- Provider: backup")
      complete_messages.first.content.should_not contain("m118-model")
      complete_messages.first.content.should_not contain("Provider: custom")
      complete_messages.first.content.should contain("- Agent: main (Resolver)")
      complete_messages.last.content.should eq("hi-complete")

      events = [] of Providers::StreamEvent
      resilient.stream([
        Providers::Message.new("system", primary_text),
        Providers::Message.new("user", "hi-stream"),
      ]) { |event| events << event }
      fallback_inner.seen.size.should eq(2)
      stream_messages = fallback_inner.seen[1]
      stream_messages.first.content.should contain("- Model: backup-model")
      stream_messages.first.content.should contain("- Provider: backup")
      stream_messages.first.content.should_not contain("m118-model")
      stream_messages.first.content.should_not contain("Provider: custom")
      events.any?(Providers::StreamCompleted).should be_true
      resilient.last_report.try(&.fallback_count).should eq(1)
    end

    it "E10 探针注入留证：中英 7 问经 Gateway 捕获 system；仅断言注入内容，不把确定性回复当模型行为" do
      dir = m118_home("probes")
      home = m118_home("probes-home")
      provider = M118CaptureProvider.new("deterministic probe reply (not a real model)")
      config = m118_config(
        memory_yaml: "  memory:\n    inject: { enabled: false }",
        agent_lines: ["display_name: Probe Agent"])
      gateway, smtp = m118_gateway(config, dir, provider, home)
      begin
        M118_PROBES.each_with_index do |(lang, question), index|
          event_id = "m118-probe-#{lang}-#{index}"
          m118_send(gateway, event_id, question, "probe@example.com")
          provider.seen.size.should eq(index + 1)
          messages = provider.seen[index]
          system = messages.first
          system.role.should eq("system")
          content = system.content
          content.should start_with("## Identity and environment\n\n")
          content.should contain("- Agent: main (Probe Agent)")
          content.should contain("- Model: deepseek-chat")
          content.should contain("- Provider: deepseek")
          content.should contain("- Platform: #{Agents::IdentityPrompt.platform_name}")
          content.should contain("- Channel: email")
          content.should match(/- Date: \d{4}-\d{2}-\d{2}/)
          content.should contain("When asked who or what you are, answer strictly from this block and the tool list.")
          content.should contain("If a fact is not listed here, say it is not provided.")
          content.should contain("Never claim to be another")
          content.should contain("product, model, vendor, or host. Answer in the same language the user used.")
          content.should_not contain("probe@example.com")
          messages.any? { |message| message.role == "user" && message.content.includes?(question) }.should be_true
        end
        provider.seen.size.should eq(M118_PROBES.size)
      ensure
        gateway.shutdown
        smtp.close
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(home)
      end
    end

    it "E10 文档同步与单一投影边界：spec 06/08/12、§4.2、§13/§14、README、roadmap、gates、WBS、m11-gate、CHANGELOG" do
      root = Path[__DIR__, "..", "..", ".."]
      spec06 = File.read(root / "docs/design/spec/06-session-memory.md")
      spec06.should contain("身份块（`identity.inject.enabled` 独立开关")
      spec06.should contain("SOUL → MEMORY → USER")
      spec06.should contain("身份块是 system 消息首段")
      spec06.should contain("`Agents::IdentityPrompt.build`")
      spec06.should contain("与 `memory.inject.enabled` 完全解耦")
      spec08 = File.read(root / "docs/design/spec/08-multi-agent.md")
      spec08.should contain("M11.8-WP1 #1215")
      spec08.should contain("IdentityPrompt.build")
      spec08.should contain("Role card")
      spec12 = File.read(root / "docs/design/spec/12-plugin-layer.md")
      spec12.should contain("#1215 起首段身份块")
      spec12.should contain("identity.inject.enabled")
      memory = File.read(root / "docs/design/proposals/agent-memory-layers.md")
      memory.should contain("→ SOUL → MEMORY → USER → 技能索引 → 工具协议 → 前台转介")
      memory.should contain("identity.inject.enabled")
      memory.should contain("身份块已落地")
      contract = File.read(root / "docs/design/proposals/agent-identity-prompt.md")
      contract.should contain("M11.8-WP3 #1150")
      contract.should contain("探针矩阵")
      contract.should contain("未验证")
      contract.should contain("IdentityFacts.from_config")
      readme = File.read(root / "docs/design/README.md")
      readme.should contain("m11-gate.md M11.8 段")
      roadmap = File.read(root / "docs/design/spec/14-roadmap.md")
      roadmap.should contain("M11.8 自动化验收（#1150）")
      gates = File.read(root / "docs/design/plan/schedule/gates.md")
      gates.should contain("M11.8-WP3 #1150")
      gates.should contain("m11-gate.md")
      gates.should contain("M11.8 段")
      wbs = File.read(root / "docs/design/plan/wbs/m11-agent-identity-prompt.md")
      wbs.should contain("实现进度（2026-12-25）")
      wbs.should contain("#1150")
      wbs.should contain("m11-gate.md")
      gate = File.read(root / "docs/design/review/m11-gate.md")
      gate.should contain("# M11.8")
      gate.should contain("M11.8-WP3 #1150")
      gate.should contain("探针矩阵")
      gate.should contain("E10")
      gate.should contain("No-Go")
      gate.should contain("未验证")
      changelog = File.read(root / "CHANGELOG.md")
      changelog.should contain("M11.8-WP3")
      changelog.should contain("#1150")
      identity_src = File.read(root / "src/agents/identity_prompt.cr")
      identity_src.should contain("class IdentityFacts")
      identity_src.should contain("def self.from_config")
      File.read(root / "src/platform/cli/gateway_skills.cr").should contain("IdentityFacts.from_config")
      File.read(root / "src/orchestration/fork/executor.cr").should contain("IdentityFacts.from_config")
    end
  end
end
