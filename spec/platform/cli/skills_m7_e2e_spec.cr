require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# M7.4-WP5（#443）全链验收桩：一次 gateway 里同时扮演主 turn 与审查 turn。
# 主 turn 的脚本按「非审查调用」的先后次序取，审查 turn 固定返回候选脚本。
class M7SkillProvider < ::Sebas::Providers::Provider
  @@calls = [] of Array(::Sebas::Providers::Message)
  @@review_script : String = %({"operations":[]})
  @@main_scripts : Array(String) = ["ok"] of String

  def self.script(review : String, main : Array(String)) : Nil
    @@review_script = review
    @@main_scripts = main
    @@calls = [] of Array(::Sebas::Providers::Message)
  end

  def self.review?(messages : Array(::Sebas::Providers::Message)) : Bool
    messages.first.content.includes?("技能沉淀审查器")
  end

  def self.main_calls : Array(Array(::Sebas::Providers::Message))
    @@calls.reject { |messages| review?(messages) }
  end

  def self.review_calls : Array(Array(::Sebas::Providers::Message))
    @@calls.select { |messages| review?(messages) }
  end

  def self.reset : Nil
    @@calls = [] of Array(::Sebas::Providers::Message)
  end

  def initialize(model : String = "fake/m7-e2e")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@calls << messages
    if M7SkillProvider.review?(messages)
      ::Sebas::Providers::Completion.new(@@review_script, nil)
    else
      index = M7SkillProvider.main_calls.size - 1
      script = @@main_scripts[index]? || "ok"
      ::Sebas::Providers::Completion.new(script, nil)
    end
  end
end

def m7_home : Path
  dir = Path[Dir.tempdir, "sebas-m7-e2e", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def with_m7_env(enabled : String, every : String, &)
  previous_enabled = ENV["SEBAS_SKILLS_REVIEW"]?
  previous_every = ENV["SEBAS_SKILLS_REVIEW_EVERY"]?
  ENV["SEBAS_SKILLS_REVIEW"] = enabled
  ENV["SEBAS_SKILLS_REVIEW_EVERY"] = every
  begin
    yield
  ensure
    if previous_enabled
      ENV["SEBAS_SKILLS_REVIEW"] = previous_enabled
    else
      ENV.delete("SEBAS_SKILLS_REVIEW")
    end
    if previous_every
      ENV["SEBAS_SKILLS_REVIEW_EVERY"] = previous_every
    else
      ENV.delete("SEBAS_SKILLS_REVIEW_EVERY")
    end
  end
end

def m7_config : ::Sebas::Platform::Config::Config
  # 随机端口（#859）：开发机/runner 常驻 gateway 时默认 18791/18790 必撞；
  # 助手头注同款口径，实际端口在 listen 后回写。
  ::Sebas::Platform::Config::Loader.from_content(gw_random_port_yaml + "\n" + <<-YAML
    channels:
      email:
        accounts:
          - id: test-acc
            platform: 127.0.0.1
            receive: imap-idle
            smtp: { port: 2525, tls: none }
            credentials: { user: me@example.com, password: p }
    agents:
      main: { model: fake/m7-e2e }
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  )
end

def m7_gateway(home : Path, dir : Path) : ::Sebas::Platform::CLI::Gateway
  previous = ENV["SEBAS_HOME"]?
  ENV["SEBAS_HOME"] = home.to_s
  begin
    ::Sebas::Platform::CLI::Gateway.new(m7_config, dir) do |agent, _key|
      M7SkillProvider.new(agent.model)
    end
  ensure
    if previous
      ENV["SEBAS_HOME"] = previous
    else
      ENV.delete("SEBAS_HOME")
    end
  end
end

def m7_turn(gateway : ::Sebas::Platform::CLI::Gateway, event_id : String, text : String) : Nil
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", "alice@example.com", text
  ))
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
end

def m7_settle_approval(gateway : ::Sebas::Platform::CLI::Gateway, approve : Bool) : Bool
  deadline = Time.instant + 20.seconds
  while Time.instant < deadline
    pending = gateway.approvals.pending_requests
    unless pending.empty?
      if approve
        gateway.approvals.approve(pending.first.id, "tester")
      else
        gateway.approvals.deny(pending.first.id, "tester")
      end
      return true
    end
    sleep 50.milliseconds
  end
  false
end

def m7_tool_call(name : String, args : String) : String
  "```json\n{\"tool\": \"#{name}\", \"args\": #{args}}\n```"
end

# 一次会话内创建 deploy-runbook 的候选脚本（body 含可检索的步骤行）。
def m7_runbook_candidate : String
  {
    "operations" => [
      {
        "op"          => "create",
        "name"        => "deploy-runbook",
        "description" => "部署顺序：先迁移再发版",
        "body"        => "## 步骤\n1. 先跑迁移\n2. 再发版\n",
        "reason"      => "用户纠正了顺序",
      },
    ],
  }.to_json
end

module Sebas
  describe "M7.4 全链端到端验收（#443：执行 → 审查候选 → 审批 → 落盘 → 按需加载 → usage）" do
    it "纠正被沉淀为技能，下一轮只给索引、skills.view 取正文，usage 记录可见" do
      home = m7_home
      dir = gateway_tmp_dir("m7-e2e-chain")
      M7SkillProvider.reset
      M7SkillProvider.script(m7_runbook_candidate, ["好的，先跑迁移再发版。"])

      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = uninitialized ::Sebas::Platform::CLI::Gateway

      with_m7_env("1", "1") do
        gateway = m7_gateway(home, dir)
        gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
          gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
        ))
        gateway.run

        # ① 执行：用户纠正部署顺序
        m7_turn(gateway, "evt-m7-1", "以后部署先跑迁移再发版，别弄反了")
        # ② 审查候选 → ③ 审批
        m7_settle_approval(gateway, true).should be_true
        wait_for(15.seconds) { File.exists?(home / "skills" / "deploy-runbook" / "SKILL.md") }.should be_true

        # ④ 下一轮：索引进 prompt、正文不进；⑤ skills.view 取正文
        M7SkillProvider.script(%({"operations":[]}), [
          m7_tool_call("skills.view", %({"name":"deploy-runbook"})),
          "按 runbook：先迁移再发版。",
        ])
        m7_turn(gateway, "evt-m7-2", "部署该按什么顺序？")
      end

      gateway.try(&.shutdown)

      system_prompt = M7SkillProvider.main_calls.first.first.content
      system_prompt.should contain("- deploy-runbook: 部署顺序：先迁移再发版")
      system_prompt.should_not contain("## 步骤")
      system_prompt.should contain("skills.view")

      # 工具结果确实进过上下文（证明正文是按需加载的，不是一开始就塞进 system）
      tool_text = M7SkillProvider.main_calls.last.map(&.content).join("\n")
      tool_text.should contain("先跑迁移")

      usage = home / "skills" / ".usage.json"
      File.exists?(usage).should be_true
      File.read(usage).should contain("deploy-runbook")

      ledger = File.read(home / "skills" / ".ledger.jsonl")
      ledger.should contain("deploy-runbook")

      FileUtils.rm_rf(home)
      M7SkillProvider.reset
    end

    it "审批拒绝时不落盘（同一链路的失败路径）" do
      home = m7_home
      dir = gateway_tmp_dir("m7-e2e-deny")
      M7SkillProvider.reset
      M7SkillProvider.script(m7_runbook_candidate, ["好的。"])

      smtp = FakeSmtpServer.new
      smtp.serve
      gateway = uninitialized ::Sebas::Platform::CLI::Gateway

      with_m7_env("1", "1") do
        gateway = m7_gateway(home, dir)
        gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
          gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
        ))
        gateway.run

        m7_turn(gateway, "evt-m7-deny", "以后先跑迁移再发版")
        m7_settle_approval(gateway, false).should be_true
        sleep 300.milliseconds
      end

      gateway.try(&.shutdown)
      File.exists?(home / "skills" / "deploy-runbook" / "SKILL.md").should be_false
      FileUtils.rm_rf(home)
      M7SkillProvider.reset
    end

    it "fork 角色卡接线：分身 system prompt 只含索引且按 role 过滤" do
      home = m7_home
      dir = gateway_tmp_dir("m7-e2e-fork")
      M7SkillProvider.reset
      M7SkillProvider.script(%({"operations":[]}), ["ok"])

      write_m7_skill(home, "generic-skill", "name: generic-skill\ndescription: 通用技能", "GENERIC BODY")
      write_m7_skill(home, "research-card", "name: research-card\ndescription: 研究角色卡\nrole: researcher", "RESEARCH BODY")
      write_m7_skill(home, "ops-card", "name: ops-card\ndescription: 运维角色卡\nrole: ops", "OPS BODY")

      gateway = uninitialized ::Sebas::Platform::CLI::Gateway
      with_m7_env("off", "5") do
        gateway = m7_gateway(home, dir)
        payload = JSON.parse({
          "task"           => "explore the options",
          "count"          => 1,
          "mode"           => "allSettled",
          "role"           => "researcher",
          "parent_session" => "agent:main:internal:main:fork-m7",
        }.to_json)
        gateway.handle_fork_command(payload)
        gateway.shutdown
      end

      member_system = M7SkillProvider.main_calls.first.first
      member_system.role.should eq("system")
      member_system.content.should contain("- generic-skill: 通用技能")
      member_system.content.should contain("- research-card: 研究角色卡")
      member_system.content.should_not contain("- ops-card")
      member_system.content.should_not contain("RESEARCH BODY")

      FileUtils.rm_rf(home)
      M7SkillProvider.reset
    end
  end
end

# 独立 helper（放文件末尾避免遮挡 describe 的阅读顺序）
def write_m7_skill(home : Path, name : String, frontmatter : String, body : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\n#{frontmatter}\n---\n\n#{body}\n")
end
