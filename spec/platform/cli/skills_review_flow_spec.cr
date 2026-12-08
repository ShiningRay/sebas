require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../support/gateway_spec_helper"
require "../../support/fake_smtp_server"

# 审查路径的 provider 桩：主 turn 返回普通答复，review turn 返回候选 JSON。
# 用 system prompt 里的审查器标记区分两次调用，避免按调用次数猜。
class SkillReviewFlowProvider < ::Sebas::Providers::Provider
  @@calls = [] of Array(::Sebas::Providers::Message)
  @@review_script : String = ""
  @@reply : String = "好的，我先跑迁移再发版。"

  def self.script(script : String, reply : String = "好的，我先跑迁移再发版。") : Nil
    @@review_script = script
    @@reply = reply
    @@calls = [] of Array(::Sebas::Providers::Message)
  end

  def self.calls : Array(Array(::Sebas::Providers::Message))
    @@calls
  end

  def self.review_calls : Array(Array(::Sebas::Providers::Message))
    @@calls.select(&.first.content.includes?("技能沉淀审查器"))
  end

  def self.reset : Nil
    @@calls = [] of Array(::Sebas::Providers::Message)
  end

  def initialize(model : String = "fake/review-flow")
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @@calls << messages
    if messages.first.content.includes?("技能沉淀审查器")
      ::Sebas::Providers::Completion.new(@@review_script, nil)
    else
      ::Sebas::Providers::Completion.new(@@reply, nil)
    end
  end
end

def with_review_sebas_home(home : Path, &)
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

def review_flow_home : Path
  dir = Path[Dir.tempdir, "sebas-skills-review-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def with_review_env(enabled : String, every : String? = nil, &)
  previous_enabled = ENV["SEBAS_SKILLS_REVIEW"]?
  previous_every = ENV["SEBAS_SKILLS_REVIEW_EVERY"]?
  ENV["SEBAS_SKILLS_REVIEW"] = enabled
  if every
    ENV["SEBAS_SKILLS_REVIEW_EVERY"] = every
  else
    ENV.delete("SEBAS_SKILLS_REVIEW_EVERY")
  end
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

def review_flow_config : ::Sebas::Platform::Config::Config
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
    bindings:
      - { channel: email, account: test-acc, peer: "*", agent: main }
    YAML
  ::Sebas::Platform::Config::Loader.from_content(yaml)
end

# 等一个后台审批出现，按意图批准或拒绝；返回是否真的处理过。
def settle_review_approval(gateway : ::Sebas::Platform::CLI::Gateway, approve : Bool,
                           timeout : Time::Span = 20.seconds) : Bool
  deadline = Time.instant + timeout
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

def run_review_turn(home : Path, approve : Bool, tag : String) : {Bool, ::Sebas::Platform::CLI::Gateway}
  config = review_flow_config
  dir = gateway_tmp_dir(tag)
  gateway = with_review_sebas_home(home) do
    ::Sebas::Platform::CLI::Gateway.new(config, dir) do |agent, _key|
      SkillReviewFlowProvider.new(agent.model)
    end
  end
  smtp = FakeSmtpServer.new
  smtp.serve
  gateway.channels.register(::Sebas::Channels::Email::EmailChannelAdapter.new(
    gw_smtp_account, gateway.bus, smtp_host: "127.0.0.1", smtp_port: smtp.port, smtp_tls: "none"
  ))
  event_id = "evt-review-#{tag}"
  gateway.bus.publish(::Sebas::Platform::Bus::InboundMessage.new(
    event_id, "email", "test-acc", "alice@example.com", "以后先跑迁移再发版，别再弄反了"
  ))
  gateway.run
  wait_for(30.seconds) { gateway.store.intent_status(event_id) == "done" }.should be_true
  handled = settle_review_approval(gateway, approve)
  {handled, gateway}
end

module Sebas
  describe "后台技能沉淀审查与审批（#446，契约 §7）" do
    it "开启后审查 turn 产出候选，审批通过即落盘技能与 ledger" do
      home = review_flow_home
      SkillReviewFlowProvider.reset
      SkillReviewFlowProvider.script({
        "operations" => [
          {
            "op"          => "create",
            "name"        => "deploy-runbook",
            "description" => "部署顺序：先迁移再发版",
            "body"        => "## 步骤\n1. 先跑迁移\n2. 再发版\n",
            "reason"      => "用户纠正了顺序",
          },
        ],
      }.to_json)

      handled = false
      gateway = nil.as(::Sebas::Platform::CLI::Gateway?)
      with_review_env("1", "1") do
        handled, gateway = run_review_turn(home, true, "review-approve")
      end

      handled.should be_true
      gateway.try(&.shutdown)
      wait_for(15.seconds) { File.exists?(home / "skills" / "deploy-runbook" / "SKILL.md") }.should be_true
      body = File.read(home / "skills" / "deploy-runbook" / "SKILL.md")
      body.should contain("先跑迁移")
      ledger = home / "skills" / ".ledger.jsonl"
      File.exists?(ledger).should be_true
      File.read(ledger).should contain("deploy-runbook")
      # 审查 turn 的 system prompt 只给索引，不给正文
      review_calls = SkillReviewFlowProvider.review_calls
      review_calls.size.should eq(1)
      FileUtils.rm_rf(home)
      SkillReviewFlowProvider.reset
    end

    it "审批被拒时不落盘" do
      home = review_flow_home
      SkillReviewFlowProvider.reset
      SkillReviewFlowProvider.script({
        "operations" => [
          {"op" => "create", "name" => "denied-skill", "description" => "不该存在", "body" => "x"},
        ],
      }.to_json)

      handled = false
      gateway = nil.as(::Sebas::Platform::CLI::Gateway?)
      with_review_env("1", "1") do
        handled, gateway = run_review_turn(home, false, "review-deny")
      end

      handled.should be_true
      gateway.try(&.shutdown)
      sleep 200.milliseconds
      File.exists?(home / "skills" / "denied-skill" / "SKILL.md").should be_false
      FileUtils.rm_rf(home)
      SkillReviewFlowProvider.reset
    end

    it "关闭开关时不起审查 turn" do
      home = review_flow_home
      SkillReviewFlowProvider.reset
      SkillReviewFlowProvider.script(%({"operations":[]}))

      gateway = nil.as(::Sebas::Platform::CLI::Gateway?)
      with_review_env("off") do
        _, gateway = run_review_turn(home, false, "review-off")
      end

      gateway.try(&.shutdown)
      SkillReviewFlowProvider.review_calls.size.should eq(0)
      FileUtils.rm_rf(home)
      SkillReviewFlowProvider.reset
    end
  end
end
