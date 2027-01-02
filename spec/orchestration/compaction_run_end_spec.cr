require "spec"
require "../../src/orchestration/run_end_compaction"
require "../../src/orchestration/workflow_directory"
require "../../src/platform/config/loader"

def compaction_test_workflow(id : String = "wf", trigger_type : String = "cron",
                             agent : String? = nil,
                             compaction : ::Sebas::Orchestration::DSL::CompactionPolicy? = nil) : ::Sebas::Orchestration::DSL::Workflow
  trigger = if trigger_type == "cron"
              ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", "")
            else
              ::Sebas::Orchestration::DSL::Trigger.new(trigger_type, "", "source")
            end
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true, trigger, [] of ::Sebas::Orchestration::DSL::Action,
    nil, agent, nil, compaction)
end

def compaction_turn_workflow(id : String = "cmp-turn", agent : String? = nil,
                             compaction : ::Sebas::Orchestration::DSL::CompactionPolicy? = nil) : ::Sebas::Orchestration::DSL::Workflow
  actions = [
    ::Sebas::Orchestration::DSL::Action.new("a0", "agent.turn", %({"prompt":"hi"}), "", "", "", 300),
  ]
  trigger = ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", "")
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true, trigger, actions, nil, agent, nil, compaction)
end

def compaction_test_config(yaml : String? = nil) : ::Sebas::Platform::Config::Config
  ::Sebas::Platform::Config::Loader.from_content(yaml || <<-YAML)
    agents:
      main:
        model: fake/chat
    YAML
end

def compaction_yaml(extra : String, enabled : Bool = true) : String
  <<-YAML
    id: cmp-wf
    enabled: #{enabled}
    trigger:
      type: webhook
      source: hooks/cmp
    actions: []
    #{extra}
    YAML
end

module Sebas
  describe "无人值守 run 终态封口的适用判定（M11.7-WP1 #993）" do
    it "缺省开启：无 compaction 块、cron 触发、内部归属会话、agent 级 enabled → 适用" do
      wf = compaction_test_workflow
      config = compaction_test_config
      wf.compaction.should be_nil
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        wf, "agent:main:engine:orchestration", config).should be_true
    end

    it "E11 workflow 级关闭开关：seal_on_run_end=false 不适用；true 适用" do
      config = compaction_test_config
      off = compaction_test_workflow(compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(false))
      on = compaction_test_workflow(compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(true))
      ctx = "agent:main:engine:orchestration"
      ::Sebas::Orchestration::RunEndCompaction.applicable?(off, ctx, config).should be_false
      ::Sebas::Orchestration::RunEndCompaction.applicable?(on, ctx, config).should be_true
    end

    it "E12 agent 级 compaction enabled=false 不适用，其他 agent 不受影响" do
      config = compaction_test_config(<<-YAML)
        gateway:
          compaction:
            idle: {enabled: true}
        agents:
          main:
            model: fake/chat
          scribe:
            model: fake/chat
            compaction:
              idle: {enabled: false}
        YAML
      main_wf = compaction_test_workflow("wf-main", agent: "main")
      scribe_wf = compaction_test_workflow("wf-scribe", agent: "scribe")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        main_wf, "agent:main:engine:orchestration", config).should be_true
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        scribe_wf, "agent:scribe:engine:orchestration", config).should be_false
      # 条件 2 按 workflow 的 agent 取配置，不按 ctx_session 的 agent 段。
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        scribe_wf, "agent:main:engine:orchestration", config).should be_false
    end

    it "触发类型闭集：cron / event / webhook / account 适用，闭集外不适用" do
      config = compaction_test_config
      %w[cron event webhook account].each do |type|
        wf = compaction_test_workflow(trigger_type: type)
        ::Sebas::Orchestration::RunEndCompaction.applicable?(
          wf, "agent:main:engine:orchestration", config).should be_true
      end
      other = compaction_test_workflow(trigger_type: "conversation")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        other, "agent:main:engine:orchestration", config).should be_false
    end

    it "E13 不封对话会话：内部归属会话与 hook 形状适用，其他会话键不适用" do
      config = compaction_test_config
      wf = compaction_test_workflow(agent: "scribe")
      acceptable = [
        "agent:scribe:engine:orchestration",
        "agent:scribe:hooks:webhook:deploy",
        "agent:main:hooks:webhook:deploy",
      ]
      acceptable.each do |ctx|
        ::Sebas::Orchestration::RunEndCompaction.applicable?(wf, ctx, config).should be_true
      end
      rejected = [
        "agent:main:tui:dm:user",
        "agent:main:engine:orchestration",
        "agent:scribe:engine:custom",
        "agent:scribe:hooks:webhook:",
        "agent:scribe:hooks:webhook:deploy:extra",
        "agent::hooks:webhook:deploy",
      ]
      rejected.each do |ctx|
        ::Sebas::Orchestration::RunEndCompaction.applicable?(wf, ctx, config).should be_false
      end
    end

    it "agent_id 去空白后为空回落 main；ctx_session_for 与 Engine 单点同口径" do
      blank = compaction_test_workflow(agent: "   ")
      ::Sebas::Orchestration::RunEndCompaction.agent_id(blank).should eq("main")
      ::Sebas::Orchestration::RunSession.for(blank).should eq("agent:main:engine:orchestration")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        blank, "agent:main:engine:orchestration", compaction_test_config).should be_true
    end

    it "E4 agent.turn 新键形 applicable? 为 true；旧 orchestration 键不适用；hook 键仍适用" do
      config = compaction_test_config
      wf = compaction_turn_workflow("cmp-turn", "scribe")
      ::Sebas::Orchestration::RunSession.for(wf, config).should eq("agent:scribe:engine:workflow:cmp-turn")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        wf, "agent:scribe:engine:workflow:cmp-turn", config).should be_true
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        wf, "agent:scribe:engine:orchestration", config).should be_false
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        wf, "agent:scribe:hooks:webhook:deploy", config).should be_true
      # internal_session? 与 applicable? 同口径
      ::Sebas::Orchestration::RunEndCompaction.internal_session?(
        wf, "agent:scribe:engine:workflow:cmp-turn", config).should be_true
      ::Sebas::Orchestration::RunEndCompaction.internal_session?(
        wf, "agent:scribe:engine:orchestration", config).should be_false
    end

    it "E4 agent.turn 下 seal_on_run_end=false 与 agent compaction enabled=false 仍不适用" do
      config = compaction_test_config
      off = compaction_turn_workflow("cmp-turn-off", "main",
        compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(false))
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        off, "agent:main:engine:workflow:cmp-turn-off", config).should be_false

      disabled_config = compaction_test_config(<<-YAML)
        gateway:
          compaction:
            idle: {enabled: true}
        agents:
          main:
            model: fake/chat
          scribe:
            model: fake/chat
            compaction:
              idle: {enabled: false}
        YAML
      scribe_wf = compaction_turn_workflow("cmp-turn-scribe", "scribe")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        scribe_wf, "agent:scribe:engine:workflow:cmp-turn-scribe", disabled_config).should be_false
      main_wf = compaction_turn_workflow("cmp-turn-main", "main")
      ::Sebas::Orchestration::RunEndCompaction.applicable?(
        main_wf, "agent:main:engine:workflow:cmp-turn-main", disabled_config).should be_true
    end
  end

  describe "workflow.compaction DSL 块（M11.7-WP1 #993）" do
    it "缺省无 compaction 块等价 seal_on_run_end=true；显式 false / 空 mapping 可解析" do
      plain = ::Sebas::Orchestration::DSL::Parser.parse_workflow(compaction_yaml(""))
      plain.compaction.should be_nil
      ::Sebas::Orchestration::RunEndCompaction.seal_enabled?(plain).should be_true

      empty = ::Sebas::Orchestration::DSL::Parser.parse_workflow(compaction_yaml("compaction: {}"))
      empty.compaction.should_not be_nil
      empty.compaction.try(&.seal_on_run_end).should be_true

      off = ::Sebas::Orchestration::DSL::Parser.parse_workflow(
        compaction_yaml("compaction:\n  seal_on_run_end: false"))
      off.compaction.should_not be_nil
      off.compaction.try(&.seal_on_run_end).should be_false
      ::Sebas::Orchestration::RunEndCompaction.seal_enabled?(off).should be_false
    end

    it "E11 非 mapping / 非布尔在解析期被拒，错误定位到 workflow.<id>.compaction.<字段>" do
      expect_raises(::Sebas::Orchestration::DSL::DSLError,
        /workflow\.cmp-wf\.compaction must be a mapping/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(compaction_yaml("compaction: true"))
      end
      expect_raises(::Sebas::Orchestration::DSL::DSLError,
        /workflow\.cmp-wf\.compaction\.seal_on_run_end must be a boolean/) do
        ::Sebas::Orchestration::DSL::Parser.parse_workflow(
          compaction_yaml("compaction:\n  seal_on_run_end: \"no\""))
      end
    end

    it "E11 未知键由 Validator 拒绝；enabled:false 的 workflow 不校验 compaction" do
      enabled_wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(
        compaction_yaml("compaction:\n  seal_on_run_end: true\n  extra: 1"))
      errors = ::Sebas::Orchestration::DSL::Validator.validate(enabled_wf, ["main"], ->(_c : String) { [] of String })
      errors.should eq(["workflow.cmp-wf.compaction.extra: unknown key"])

      disabled_wf = ::Sebas::Orchestration::DSL::Parser.parse_workflow(
        compaction_yaml("compaction:\n  seal_on_run_end: true\n  extra: 1", enabled: false))
      ::Sebas::Orchestration::DSL::Validator.validate(disabled_wf, ["main"], ->(_c : String) { [] of String }).should be_empty
      entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
        compaction_yaml("compaction:\n  extra: 1"), "cmp-wf.yaml", ["main"], ->(_c : String) { [] of String })
      entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Invalid)
      entry.errors.should contain("workflow.cmp-wf.compaction.extra: unknown key")

      disabled_entry = ::Sebas::Orchestration::WorkflowDirectory.classify(
        compaction_yaml("compaction:\n  extra: 1", enabled: false), "cmp-wf.yaml", ["main"],
        ->(_c : String) { [] of String })
      disabled_entry.status.should eq(::Sebas::Orchestration::WorkflowDirectory::Status::Disabled)
    end
  end
end
