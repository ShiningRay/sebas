require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

class SoloSpecSessionTool < ::Sebas::Tools::Tool
  getter sessions = [] of String
  @mutex = Mutex.new

  def initialize
    super("probe.solo", "records solo session", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @mutex.synchronize { @sessions << ctx.session_key }
    ::Sebas::Tools::ToolResult.success("ok")
  end
end

private def solo_wf_tmp(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-solo-wf", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def solo_wf(id : String, type : String = "cron", source : String = "* * * * *",
                    agent : String? = nil, with_probe : Bool = false) : Sebas::Orchestration::DSL::Workflow
  actions = if with_probe
              [Sebas::Orchestration::DSL::Action.new("a0", "probe.solo", "{}", "", "", "", 300)]
            else
              [] of Sebas::Orchestration::DSL::Action
            end
  Sebas::Orchestration::DSL::Workflow.new(
    id, "solo test", true, Sebas::Orchestration::DSL::Trigger.new(type, source, source), actions, nil, agent)
end

private def solo_task_session(store : Sebas::Platform::Store::Store, run_id : String) : String?
  raw = store.task_payload(run_id)
  raw ? JSON.parse(raw.to_s)["session"]?.try(&.as_s?) : nil
end

module Sebas
  describe "solo workflow ownership derivation" do
    it "derives omitted workflow agent from the current config snapshot and locks stale agent fields in solo" do
      dir = solo_wf_tmp("engine")
      store = Platform::Store::Store.new(dir / "sebas.db")
      tool = SoloSpecSessionTool.new
      registry = Tools::Registry.new
      registry.register(tool)
      engine = Orchestration::Engine.new(store, Tools::Executor.new(registry, Channels::Registry.new))

      multi_cfg = Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main: { model: fake/main }
          scribe: { model: fake/scribe }
        YAML
      solo_cfg = Platform::Config::Loader.from_content(<<-YAML)
        mode: solo
        agents:
          assistant: { model: fake/assistant }
        YAML
      current_cfg = multi_cfg
      engine.config_provider = -> { current_cfg }

      plain = solo_wf("plain", "webhook", "hooks/plain", nil, true)
      explicit = solo_wf("explicit", "webhook", "hooks/explicit", "scribe", false)
      engine.ctx_session_for(plain).should eq("agent:main:engine:orchestration")
      engine.ctx_session_for(explicit).should eq("agent:scribe:engine:orchestration")

      current_cfg = solo_cfg
      engine.ctx_session_for(plain).should eq("agent:assistant:engine:orchestration")
      engine.ctx_session_for(explicit).should eq("agent:assistant:engine:orchestration")

      engine.run_sync(plain, "solo-evt-tool").ok?.should be_true
      tool.sessions.should eq(["agent:assistant:engine:orchestration"])

      # replay 未显式传 ctx_session 时也走同一派生点
      replay_wf = solo_wf("replay-wf", "cron", "* * * * *", nil, false)
      replay_id = engine.replay(replay_wf, "run:replay-wf:orig:replay:1", "run:replay-wf:orig", 1, "orig") || ""
      replay_id.should_not be_empty
      solo_task_session(store, replay_id).should eq("agent:assistant:engine:orchestration")
      store.close
    end

    it "uses the solo owner for run-end compaction settings and applicability" do
      config = Platform::Config::Loader.from_content(<<-YAML)
        mode: solo
        agents:
          assistant:
            model: fake/chat
            compaction:
              idle:
                enabled: false
        YAML
      wf = solo_wf("compact-wf", "cron", "* * * * *")
      ctx = Orchestration::RunSession.for(wf, config)
      ctx.should eq("agent:assistant:engine:orchestration")
      Orchestration::RunEndCompaction.agent_id(wf, config).should eq("assistant")
      # 若误用 main 查 compaction 设置，main 缺省会得到默认 enabled=true，断言即失败
      Orchestration::RunEndCompaction.applicable?(wf, ctx, config).should be_false
      Orchestration::RunEndCompaction.internal_session?(wf, ctx, config).should be_true
    end

    it "derives webhook/event/account trigger runs to the sole agent when workflow.agent is omitted" do
      dir = solo_wf_tmp("triggers")
      store = Platform::Store::Store.new(dir / "sebas.db")
      engine = Orchestration::Engine.new(store, Tools::Executor.new(Tools::Registry.new, Channels::Registry.new))
      config = Platform::Config::Loader.from_content("mode: solo\nagents:\n  assistant: { model: fake/a }\n")
      engine.config_provider = -> { config }
      bus = Platform::Bus::Bus.new(16)
      manager = Orchestration::TriggerManager.new(engine, bus)

      engine.register(solo_wf("wf-wh", "webhook", "hooks/deploy"))
      engine.register(solo_wf("wf-ev", "event", "email.message.received"))
      engine.register(solo_wf("wf-acc", "account", "disconnected"))
      manager.load_from_registry

      manager.fire_webhook("hooks/deploy", "{}", "evt-solo-wh").should be_true
      manager.dispatch_event(Platform::Bus::InboundMessage.new("evt-solo-ev", "email", "acc", "peer", "hi"))
      manager.dispatch_event(Platform::Bus::AccountEvent.new("evt-solo-acc", "email", "acc", "disconnected"))

      expected = "agent:assistant:engine:orchestration"
      solo_task_session(store, "run:wf-wh:evt-solo-wh").should eq(expected)
      solo_task_session(store, "run:wf-ev:evt-solo-ev").should eq(expected)
      solo_task_session(store, "run:wf-acc:evt-solo-acc").should eq(expected)
      bus.close
      store.close
    end

    it "validates workflow.agent against solo agent set, treats blank as omitted and derives hook keys" do
      account_ids = ->(_channel : String) { [] of String }
      blank = solo_wf("blank-agent", "webhook", "hooks/blank", "  ")
      Orchestration::DSL::Validator.validate(blank, ["assistant"], account_ids).should be_empty

      other = solo_wf("other-agent", "webhook", "hooks/other", "scribe")
      errors = Orchestration::DSL::Validator.validate(other, ["assistant"], account_ids)
      errors.should contain("workflow.other-agent.agent: unknown agent 'scribe'")

      omitted = solo_wf("omit", "webhook", "hooks/omit", nil)
      entry = Orchestration::WorkflowDirectory.classify(<<-YAML, "omit.yaml", ["assistant"], account_ids)
        id: omit
        enabled: true
        trigger: { type: webhook, source: hooks/omit }
        actions: []
        YAML
      entry.status.loaded?.should be_true

      solo_cfg = Platform::Config::Loader.from_content("mode: solo\nagents:\n  assistant: { model: fake/a }\n")
      Orchestration::RunSession.hook("deploy", omitted.agent, solo_cfg.default_agent_id, solo_cfg.solo?).should eq("agent:assistant:hooks:webhook:deploy")
      key = Platform::CLI::GatewayHooks.hook_session_key("deploy", "scribe", "assistant", true)
      key.should eq("agent:assistant:hooks:webhook:deploy")
      key.split(":").size.should eq(5)
      Platform::CLI::GatewayHooks.hook_session_key("deploy", "scribe").should eq("agent:scribe:hooks:webhook:deploy")
    end

    it "locks agent segment of explicit, replay and resumed workflow sessions in solo while non-solo stays unchanged" do
      dir = solo_wf_tmp("lock-owner")
      store = Platform::Store::Store.new(dir / "sebas.db")
      tool = SoloSpecSessionTool.new
      registry = Tools::Registry.new
      registry.register(tool)
      engine = Orchestration::Engine.new(store, Tools::Executor.new(registry, Channels::Registry.new))
      solo_cfg = Platform::Config::Loader.from_content("mode: solo\nagents:\n  assistant: { model: fake/a }\n")
      multi_cfg = Platform::Config::Loader.from_content("agents:\n  scribe: { model: fake/s }\n")
      current_cfg = solo_cfg
      engine.config_provider = -> { current_cfg }
      wf = solo_wf("wf-lock", "cron", "* * * * *", nil, true)
      engine.register(wf)

      Orchestration::RunSession.lock_owner("agent:scribe:engine:orchestration", solo_cfg)
        .should eq("agent:assistant:engine:orchestration")
      Orchestration::RunSession.lock_owner("agent:scribe:hooks:webhook:deploy", solo_cfg)
        .should eq("agent:assistant:hooks:webhook:deploy")
      Orchestration::RunSession.lock_owner("agent:scribe:acc:email:p", multi_cfg)
        .should eq("agent:scribe:acc:email:p")

      engine.run_sync(wf, "evt-lock-explicit", ctx_session: "agent:scribe:acc1:email:peer1").ok?.should be_true
      tool.sessions.last.should eq("agent:assistant:acc1:email:peer1")

      replay_id = engine.replay(wf, "run:wf-lock:orig:replay:1", "run:wf-lock:orig", 1, "orig",
        ctx_session: "agent:scribe:hooks:webhook:deploy") || raise "replay not started"
      deadline = Time.instant + 5.seconds
      while Time.instant < deadline && store.task_status?(replay_id) != "done"
        sleep 10.milliseconds
      end
      store.task_status?(replay_id).should eq("done")
      JSON.parse(store.task_payload(replay_id).to_s)["session"].as_s.should eq("agent:assistant:hooks:webhook:deploy")
      tool.sessions.last.should eq("agent:assistant:hooks:webhook:deploy")

      resume_id = "run:wf-lock:evt-resume-old"
      store.record_intent(resume_id, "workflow_run", wf.id)
      store.finish_intent(resume_id, "dispatched")
      store.create_task(resume_id, "run",
        payload: {workflow: wf.id, session: "agent:scribe:acc9:email:peer9"}.to_json)
      engine.resume_interrupted.should eq(1)
      store.task(resume_id).status.should eq("done")
      tool.sessions.last.should eq("agent:assistant:acc9:email:peer9")

      current_cfg = multi_cfg
      engine.run_sync(wf, "evt-lock-multi", ctx_session: "agent:scribe:acc:email:plain").ok?.should be_true
      tool.sessions.last.should eq("agent:scribe:acc:email:plain")
      store.close
    end
  end
end
