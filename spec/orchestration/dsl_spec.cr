require "spec"
require "../../src/orchestration/dsl/dsl"

def valid_workflow_yaml : String
  <<-YAML
    id: inbox-triage
    description: 工作邮箱收件分流摘要
    enabled: true
    trigger:
      type: event
      source: email.work-account.message.received
    actions:
      - id: notify
        tool: message.send
        args:
          channel: email
          peer: "me@example.com"
          content: "triaged"
        idempotency_key: "notify:${trigger.event_id}"
    YAML
end

# agent.turn 单动作 workflow（M13.2-WP1 #1274）：args 以 YAML 流式标量/映射原样写入。
def agent_turn_workflow_yaml(args : String, extra : String = "") : String
  <<-YAML
    id: turn-wf
    trigger:
      type: cron
      schedule: "0 9 * * *"
    actions:
      - id: turn
        tool: agent.turn
        args: #{args}
        #{extra}
    YAML
end

module Sebas
  describe "orchestration DSL (M2-WP1)" do
    it "parses the design.md §7.6 example shape into typed workflow" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml)
      wf.id.should eq("inbox-triage")
      wf.trigger.type.should eq("event")
      wf.trigger.source.should eq("email.work-account.message.received")
      wf.actions.size.should eq(1)
      wf.actions.first.tool.should eq("message.send")
      wf.actions.first.idempotency_key.should contain("event_id")
      ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String }).should be_empty
    end

    it "parses the weekly-report cron + approval example" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: weekly-report
        trigger:
          type: cron
          schedule: "0 9 * * 1-5"
        actions:
          - id: send
            tool: message.send
            args: { channel: wecom, peer: "me", content: "report" }
            idempotency_key: "weekly:${trigger.scheduled_at}"
            approval: { mode: manual, timeout_seconds: 3600 }
        YAML
      )
      wf.trigger.schedule.should eq("0 9 * * 1-5")
      wf.actions.first.approval_mode.should eq("manual")
      wf.actions.first.approval_timeout.should eq(3600)
      ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String }).should be_empty
    end

    it "reports readable errors with line numbers for broken YAML" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /line \d+/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow("id: broken\n  actions: [oops\n")
      end
    end

    it "collects validation errors: unknown tool, missing idempotency, bad agent, dup ids" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: bad-wf
        trigger:
          type: cron
          schedule: "not a cron"
        actions:
          - id: a1
            tool: message.send
            args: { content: "x" }
          - id: a1
            tool: mystery.tool
          - id: a3
            tool: subagent.ask
            args: { agent: ghost }
          - id: a4
            tool: message.send
            args: { content: "y" }
            replay: maybe
          - id: a5
            tool: message.send
            approval: { mode: auto }
        YAML
      )
      errors = ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      joined = errors.join("\n")
      joined.should contain("cron schedule must have 5 or 6 fields")
      joined.should contain("message.send requires idempotency_key")
      joined.should contain("duplicate action id")
      joined.should contain("unknown tool 'mystery.tool'")
      # M4x-Comm-WP3 #187：subagent.ask 已移出白名单（校验期即报，不再有
      # 「白名单有、执行无」的运行期失败路径）
      joined.should contain("unknown tool 'subagent.ask'")
      joined.should contain("replay must be safe or effectful")
      joined.should contain("approval.mode must be manual/smart/off")
    end

    # M9.6-WP1 #736（契约 workflow-exec-agent.md §3）：顶层 agent 可省；存在性
    # 错即整条拒绝，空串视同缺省，六参 Workflow.new 兼容。
    it "parses agent and validates existence" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml.sub(
        "description: 工作邮箱收件分流摘要",
        "description: 工作邮箱收件分流摘要\nagent: ops"))
      wf.agent.should eq("ops")
      ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main", "ops"], ->(_c : String) { [] of String }).should be_empty
    end

    it "defaults agent to nil when absent or blank" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml)
      wf.agent.should be_nil
      blank = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml.sub(
        "description: 工作邮箱收件分流摘要",
        "description: 工作邮箱收件分流摘要\nagent: \"   \""))
      blank.agent.should be_nil
    end

    it "rejects unknown agent at load validation" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml.sub(
        "description: 工作邮箱收件分流摘要",
        "description: 工作邮箱收件分流摘要\nagent: ghost"))
      errors = ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      errors.should eq(["workflow.inbox-triage.agent: unknown agent 'ghost'"])
    end

    it "keeps six-argument Workflow.new callers working" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(valid_workflow_yaml)
      rebuilt = ::Sebas::Orchestration::DSL::Workflow.new(
        wf.id, wf.description, wf.enabled, wf.trigger, wf.actions, wf.batch)
      rebuilt.agent.should be_nil
    end

    it "rejects subagent.ask even when the target agent exists" do
      # 守卫：哪怕目标 agent 合法，移除案也不放行——防止未来有人把工具名加回
      # KNOWN_TOOLS 却不接执行体（白名单有、执行无的回归闸）。
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: ask-wf
        trigger:
          type: cron
          schedule: "0 9 * * *"
        actions:
          - id: ask
            tool: subagent.ask
            args: { agent: main, prompt: "hi" }
        YAML
      )
      errors = ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      errors.should contain("workflow.ask-wf.actions[ask]: unknown tool 'subagent.ask'")
    end

    it "fails on missing required sections" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /trigger is required/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow("id: no-trigger\nactions: []\n")
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /id is required/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow("trigger:\n  type: webhook\n  source: s\nactions: []\n")
      end
    end
  end
  describe "workflow recovery 配置（M10-WP3 #831）" do
    it "parses recovery section with enabled and max_attempts" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: rec-wf
        trigger:
          type: webhook
          source: hooks/rec
        recovery:
          enabled: false
          max_attempts: 2
        actions:
          - id: a
            tool: memory.save
            args: { content: "x" }
        YAML
      )
      policy = wf.recovery.should_not be_nil
      policy.enabled.should be_false
      policy.max_attempts.should eq(2)
    end

    it "defaults to nil (Q7=C) when section missing" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: rec-default
        trigger:
          type: webhook
          source: hooks/rec
        actions:
          - id: a
            tool: memory.save
            args: { content: "x" }
        YAML
      )
      wf.recovery.should be_nil
    end

    it "rejects non-mapping and invalid values" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /must be a mapping/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: true\nactions: []\n")
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /max_attempts/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: {max_attempts: 0}\nactions: []\n")
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /enabled/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: {enabled: \"yes\"}\nactions: []\n")
      end
    end

    it "parses deadline_seconds and rejects non-positive values（M10-WP6 #834）" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(<<-YAML
        id: rec-deadline
        trigger:
          type: webhook
          source: hooks/rec-dl
        recovery:
          deadline_seconds: 7200
        actions:
          - id: a
            tool: memory.save
            args: { content: "x" }
        YAML
      )
      policy = wf.recovery.should_not be_nil
      policy.deadline_seconds.should eq(7200)

      expect_raises(::Sebas::Orchestration::DSL::DSLError, /deadline_seconds/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: {deadline_seconds: 0}\nactions: []\n")
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /deadline_seconds/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: {deadline_seconds: -5}\nactions: []\n")
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError, /deadline_seconds/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          "id: w\ntrigger: {type: webhook, source: s}\nrecovery: {deadline_seconds: \"soon\"}\nactions: []\n")
      end
    end
  end
  describe "agent.turn DSL 白名单与参数闭集（M13.2-WP1 #1274，契约 workflow-agent-turn.md §4.1 / E1–E2）" do
    it "E1 合法 agent.turn（仅 prompt、非空、≤16384 字节）在白名单内并通过校验" do
      ::Sebas::Orchestration::DSL::Validator::KNOWN_TOOLS.should contain("agent.turn")
      ["x" * 16384, "字" * 5461].each do |prompt| # 5461 个三字节字符 = 16383 字节
        wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(agent_turn_workflow_yaml(
          args: %({ prompt: "#{prompt}" }), extra: "replay: safe"))
        wf.actions.first.tool.should eq("agent.turn")
        ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String }).should be_empty
      end
      empty_replay = ::Sebas::Orchestration::DSL::Parser.parse_workflow(agent_turn_workflow_yaml(args: %({ prompt: "hi" })))
      ::Sebas::Orchestration::DSL::Validator.validate(empty_replay, ["main"], ->(_c : String) { [] of String }).should be_empty
    end

    it "E2 参数反例逐项拒绝且定位到 workflow.<id>.actions[<action_id>]" do
      tag = "workflow.turn-wf.actions[turn]"
      too_long = "x" * 16385
      too_long_mb = "字" * 5462 # 16386 字节：按字节而非字符计
      cases = [
        {args: %("just a string"), extra: "", error: "#{tag}.args: must be a JSON object"},
        {args: %({ prompt: "" }), extra: "", error: "#{tag}.args.prompt: must not be empty"},
        {args: %({ prompt: "   " }), extra: "", error: "#{tag}.args.prompt: must not be empty"},
        {args: %({}), extra: "", error: "#{tag}.args.prompt: is required"},
        {args: %({ prompt: 42 }), extra: "", error: "#{tag}.args.prompt: must be a string"},
        {args: %({ prompt: "#{too_long}" }), extra: "", error: "#{tag}.args.prompt: must be at most 16384 bytes (got 16385)"},
        {args: %({ prompt: "#{too_long_mb}" }), extra: "", error: "#{tag}.args.prompt: must be at most 16384 bytes (got 16386)"},
        {args: %({ prompt: "hi", session_mode: "fork" }), extra: "", error: "#{tag}.args.session_mode: unknown key"},
        {args: %({ prompt: "hi", task: "t" }), extra: "", error: "#{tag}.args.task: unknown key"},
        {args: %({ prompt: "hi" }), extra: "idempotency_key: \"turn:${trigger.event_id}\"", error: "#{tag}: agent.turn 使用 run/action 派生幂等，不支持自定义 idempotency_key"},
        {args: %({ prompt: "hi" }), extra: "approval: { mode: manual }", error: "#{tag}: agent.turn 不支持动作级 approval 配置"},
        {args: %({ prompt: "hi" }), extra: "replay: maybe", error: "#{tag}: replay must be safe or effectful (got 'maybe')"},
      ]
      cases.each do |spec_case|
        wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          agent_turn_workflow_yaml(args: spec_case[:args], extra: spec_case[:extra]))
        errors = ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
        errors.join("\n").should(contain(spec_case[:error]), "args=#{spec_case[:args][0, 40]} extra=#{spec_case[:extra]}")
      end
    end

    it "E2 直接构造的非法 JSON args 也拒绝，不抛裸异常" do
      wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(agent_turn_workflow_yaml(args: %({ prompt: "hi" })))
      broken = ::Sebas::Orchestration::DSL::Workflow.new(wf.id, wf.description, wf.enabled, wf.trigger,
        [::Sebas::Orchestration::DSL::Action.new("turn", "agent.turn", "{not json", "", "", "", 300)], nil, nil)
      errors = ::Sebas::Orchestration::DSL::Validator.validate(broken, ["main"], ->(_c : String) { [] of String })
      errors.should eq(["workflow.turn-wf.actions[turn].args: must be a JSON object"])
    end
  end
end
