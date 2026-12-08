require "spec"
require "../../../src/agents/skills/review"
require "../../../src/providers/providers"

# 审查 turn 的 provider 桩：按脚本返回一次 completion，记录收到的消息。
class SkillReviewProbeProvider < ::Sebas::Providers::Provider
  @script : String
  @error : String?
  @calls = [] of Array(::Sebas::Providers::Message)

  def initialize(@script : String = "", @error : String? = nil)
    super("fake/review")
  end

  def calls : Array(Array(::Sebas::Providers::Message))
    @calls
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @calls << messages
    ::Sebas::Providers::Completion.new(@script, @error)
  end
end

def skill_review_probe(text : String = "", error : String? = nil) : SkillReviewProbeProvider
  SkillReviewProbeProvider.new(text, error)
end

def skill_review_sample(op : String = "create", name : String = "deploy-runbook",
                        body : String = "## 步骤\n1. 先看日志\n") : String
  {
    "operations" => [
      {
        "op"          => op,
        "name"        => name,
        "description" => "部署排障的固定顺序",
        "body"        => body,
        "reason"      => "用户纠正了两次部署顺序",
      },
    ],
  }.to_json
end

module Sebas
  describe "后台技能沉淀审查（#446，契约 §7）" do
    it "系统提示写明捕获信号、排除项与更新优先级" do
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { skill_review_probe.as(::Sebas::Providers::Provider) })

      prompt = review.prompt(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "agent:main:local:tui:operator",
        agent_name: "main",
        transcript: ["[user] 以后先跑迁移再发版", "[agent] 收到"],
        index: "- deploy-runbook: 部署排障"))
      system = prompt.first.content

      system.should contain("技能沉淀审查器")
      system.should contain("一次性任务叙事")
      system.should contain("瞬时环境故障")
      system.should contain("未验证")
      system.should contain("优先更新已经加载过的技能")
      system.should contain("新类级技能")
      system.should contain("既有类级技能")
      system.should contain("只输出 JSON")
      parts = prompt.last.content
      parts.should contain("以后先跑迁移再发版")
    end

    it "解析合法 JSON 产出候选操作" do
      provider = skill_review_probe(skill_review_sample)
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { provider.as(::Sebas::Providers::Provider) })

      outcome = review.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "agent:main:local:tui:operator", agent_name: "main",
        transcript: ["[user] 先跑迁移"], index: ""))

      outcome.ok?.should be_true
      outcome.operations.size.should eq(1)
      operation = outcome.operations.first
      operation.op.should eq("create")
      operation.name.should eq("deploy-runbook")
      (operation.body || "").should contain("先看日志")
      provider.calls.size.should eq(1)
    end

    it "代码围栏包裹的 JSON 也能解析" do
      fenced = "```json\n#{skill_review_sample}\n```"
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { skill_review_probe(fenced).as(::Sebas::Providers::Provider) })

      outcome = review.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "s", agent_name: "main", transcript: ["x"], index: ""))
      outcome.ok?.should be_true
      outcome.operations.size.should eq(1)
    end

    it "坏 JSON、未知 op、空正文、非法名称都被拒，坏条目不影响好条目" do
      text = {
        "operations" => [
          {"op" => "delete", "name" => "x", "body" => "b"},
          {"op" => "create", "name" => "Bad Name", "body" => "b"},
          {"op" => "create", "name" => "empty-body", "body" => ""},
          {"op" => "create", "name" => "good", "description" => "ok", "body" => "keep me"},
        ],
      }.to_json
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { skill_review_probe(text).as(::Sebas::Providers::Provider) })

      outcome = review.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "s", agent_name: "main", transcript: ["x"], index: ""))
      outcome.operations.map(&.name).should eq(["good"])

      broken = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { skill_review_probe("这不是 JSON").as(::Sebas::Providers::Provider) })
      broken_outcome = broken.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "s", agent_name: "main", transcript: ["x"], index: ""))
      broken_outcome.ok?.should be_false
      broken_outcome.error.should_not be_nil
    end

    it "超过 max_ops 的候选被截断" do
      text = {
        "operations" => (1..5).map do |i|
          {"op" => "create", "name" => "skill-#{i}", "description" => "d#{i}", "body" => "b#{i}"}
        end,
      }.to_json
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1, max_ops: 2),
        ->(_id : String) { skill_review_probe(text).as(::Sebas::Providers::Provider) })

      outcome = review.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "s", agent_name: "main", transcript: ["x"], index: ""))
      outcome.operations.size.should eq(2)
      outcome.operations.map(&.name).should eq(["skill-1", "skill-2"])
    end

    it "provider 失败转成 error，不向调用方上抛" do
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 1),
        ->(_id : String) { skill_review_probe(error: "boom").as(::Sebas::Providers::Provider) })

      outcome = review.review(::Sebas::Agents::Skills::Review::Request.new(
        session_key: "s", agent_name: "main", transcript: ["x"], index: ""))
      outcome.ok?.should be_false
      (outcome.error || "").should contain("boom")
    end

    it "间隔与开关决定是否到期" do
      review = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: 5),
        ->(_id : String) { skill_review_probe.as(::Sebas::Providers::Provider) })

      review.due?(1).should be_false
      review.due?(5).should be_true
      review.due?(10).should be_true

      disabled = ::Sebas::Agents::Skills::Review.new(
        ::Sebas::Agents::Skills::Review::Config.new(enabled: false, every_turns: 5),
        ->(_id : String) { skill_review_probe.as(::Sebas::Providers::Provider) })
      disabled.due?(5).should be_false
    end
  end
end
