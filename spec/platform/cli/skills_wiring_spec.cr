require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/providers/fake_provider"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 记录每轮 messages 的 provider（M7.4-WP1 生产接线观测点）：
# 技能是否真的进了 system prompt，只能从 provider 侧看实参。
class SkillsRecordingProvider < ::Sebas::Providers::Provider
  @@scripts = [] of String
  @@count = 0
  @@seen = [] of Array(::Sebas::Providers::Message)

  def self.scripts=(scripts : Array(String))
    @@scripts = scripts
    @@count = 0
    @@seen = [] of Array(::Sebas::Providers::Message)
  end

  def self.seen : Array(Array(::Sebas::Providers::Message))
    @@seen
  end

  def self.reset : Nil
    @@scripts = [] of String
    @@count = 0
    @@seen = [] of Array(::Sebas::Providers::Message)
  end

  def initialize(model : String = "fake/scripted")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@seen << messages
    idx = @@count
    @@count += 1
    ::Sebas::Providers::Completion.new(@@scripts[idx]? || "script exhausted", nil)
  end
end

def skills_spec_home : Path
  dir = Path[Dir.tempdir, "sebas-skills-wiring-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

# 用 SEBAS_HOME 驱动**生产解析路径**（Verifier must_fix-2）：
# Gateway 构造期经 HomeResolver 解析 `<SEBAS_HOME>/skills/`，不是 spec 自设根。
# 把 use_default_skills_root 当唯一入口的 spec 会遮蔽生产解析路径——
# 解析写错也照样绿。
def with_sebas_home(home : Path, &)
  previous = ENV["SEBAS_HOME"]?
  ENV["SEBAS_HOME"] = home.to_s
  begin
    yield
  ensure
    if previous
      ENV["SEBAS_HOME"] = previous
    else
      ENV.delete("SEBAS_HOME")
    end
  end
end

def write_wiring_skill(home : Path, name : String, frontmatter : String, body : String) : Nil
  dir = home / "skills" / name
  Dir.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\n#{frontmatter}\n---\n\n#{body}")
end

# 带 skills 字段的 gateway 配置（agents.main.skills 是 Agent allowlist）。
def gw_skills_config(skills_yaml : String) : ::Sebas::Platform::Config::Config
  yaml = gw_random_port_yaml + "\n" + <<-YAML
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
        model: fake/chat
        #{skills_yaml}
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

# 起一个只跑一轮的 gateway，返回 provider 观测到的 system prompt。
# 技能库根由 SEBAS_HOME 驱动生产解析（不调 use_default_skills_root）。
# home 为 nil 时不改写 SEBAS_HOME（调用方自己控制，用于测解析失败路径）。
def run_one_turn(home : Path?, skills_yaml : String, event_id : String,
                 tag : String, peer : String) : String
  SkillsRecordingProvider.scripts = ["final answer"]
  config = gw_skills_config(skills_yaml)
  dir = gateway_tmp_dir(tag)
  build = -> { ::Sebas::Platform::CLI::Gateway.new(config, dir) { |agent, _key| SkillsRecordingProvider.new(agent.model) } }
  gateway = home ? with_sebas_home(home) { build.call } : build.call
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", peer, "run with skills"
  ))
  gateway.run
  ok = wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }
  gateway.shutdown
  ok.should be_true
  SkillsRecordingProvider.seen.first.first.content
end

module Sebas
  describe "技能库生产接线（M7.4-WP1，#447；契约 §4.3/§10 第 1 条）" do
    it "Agent turn 的 system prompt 只含技能索引，正文不注入（allowlist 为 nil = 全集）" do
      home = skills_spec_home
      write_wiring_skill(home, "email-triage", "name: email-triage\ndescription: Triage incoming mail",
        "PROCEDURE: summarise then draft")
      content = run_one_turn(home, "", "evt-skills-1", "skills-turn", "alice@example.com")

      content.should contain("## Skills index (1)")
      content.should contain("- email-triage: Triage incoming mail")
      # 渐进式披露（#446）：正文不进 system prompt，需要时由 skills.view 读取。
      content.should_not contain("PROCEDURE: summarise then draft")
      content.should contain("skills.view")
      # 工具协议仍在同一段（技能注入不是替换）
      content.should contain("You can call tools")
      # 工具面边界（防模型幻觉出会话外工具）：只存在列出的工具、禁止 native tool calling
      content.should contain("Only the tools listed above exist in this session")
      content.should contain("there is no shell/bash/terminal unless it is listed above")
      content.should contain("Never use native tool/function calling")
      # 不得把未执行的工具调用说成成功（虚构 status/seq/score 回执事故）
      content.should contain("Never claim that a tool ran")
      content.should contain("If no tool result arrived, say the tool was not executed")
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end

    it "AgentConfig.skills allowlist 只注入指定技能（未列出的不进 prompt）" do
      home = skills_spec_home
      write_wiring_skill(home, "keep-skill", "name: keep-skill\ndescription: kept", "KEPT BODY TEXT")
      write_wiring_skill(home, "drop-skill", "name: drop-skill\ndescription: dropped", "DROPPED BODY TEXT")
      content = run_one_turn(home, "skills: [keep-skill]", "evt-skills-2", "skills-allowlist", "bob@example.com")

      content.should contain("- keep-skill: kept")
      content.should_not contain("- drop-skill")
      content.should_not contain("KEPT BODY TEXT")
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end

    # 角色卡隔离（Verifier must_fix-1）：主 turn 不能拿到 fork 专用角色卡。
    it "主 turn 不注入带 role 的角色卡（只有通用技能）" do
      home = skills_spec_home
      write_wiring_skill(home, "generic-skill", "name: generic-skill\ndescription: general", "GENERIC BODY")
      write_wiring_skill(home, "research-card",
        "name: research-card\ndescription: role card\nrole: researcher", "RESEARCH ONLY BODY")
      content = run_one_turn(home, "", "evt-skills-card", "skills-main-turn", "dave@example.com")

      content.should contain("- generic-skill: general")
      content.should_not contain("- research-card")
      content.should_not contain("RESEARCH ONLY BODY")
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end

    it "技能库为空时 system prompt 不含技能段（不伪造空标题）" do
      home = skills_spec_home
      content = run_one_turn(home, "", "evt-skills-3", "skills-empty", "carol@example.com")
      content.should_not contain("## Skills index")
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end

    # 根不可解析（Verifier 终验 must_fix）：之前这条用例名叫「SEBAS_HOME 不可
    # 解析」但实际只是把技能目录留空，两者现象相同、因果不同——它证明的是
    # 「没有技能文件就不注入」，不是「解析失败不退回第二处」。这里改成真的
    # 让解析失败（空白 SEBAS_HOME 是 HomeResolver 的拒启条件），再断言
    # turn 仍然正常完成、且 system prompt 里没有技能段。
    it "SEBAS_HOME 不可解析时技能库关闭（空库），turn 仍正常完成" do
      home = skills_spec_home
      # home=nil：不让 run_one_turn 改写 SEBAS_HOME，由本用例显式设成空白。
      with_sebas_home(Path["   "]) do
        # with_sebas_home 会写成字符串 "   "（空白），HomeResolver 对它拒启。
        content = run_one_turn(nil, "", "evt-skills-4", "skills-nohome", "erin@example.com")
        content.should_not contain("## Skills index")
        content.should contain("You can call tools")
      end
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end

    it "handle_fork_command 把技能面注入分身 system prompt（role 过滤 + allowlist）" do
      home = skills_spec_home
      write_wiring_skill(home, "generic-skill", "name: generic-skill\ndescription: general", "GENERIC BODY")
      write_wiring_skill(home, "research-card",
        "name: research-card\ndescription: research role card\nrole: researcher", "RESEARCH BODY")
      write_wiring_skill(home, "ops-card", "name: ops-card\ndescription: ops role card\nrole: ops", "OPS BODY")

      config = gw_skills_config("")
      dir = gateway_tmp_dir("skills-fork")
      gateway = with_sebas_home(home) do
        ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
          SkillsRecordingProvider.new(agent.model)
        end
      end

      payload = JSON.parse({
        "task"           => "explore the options",
        "count"          => 1,
        "mode"           => "allSettled",
        "role"           => "researcher",
        "parent_session" => "agent:main:internal:main:fork-cli",
      }.to_json)
      gateway.handle_fork_command(payload)
      gateway.shutdown

      member_system = SkillsRecordingProvider.seen.first.first
      member_system.role.should eq("system")
      # 通用技能 + 匹配角色的角色卡进 prompt
      member_system.content.should contain("- generic-skill: general")
      member_system.content.should contain("- research-card: research role card")
      # 不匹配角色的角色卡不注入（契约 §4.3）
      member_system.content.should_not contain("- ops-card")
      FileUtils.rm_rf(home)
      SkillsRecordingProvider.reset
    end
  end
end
