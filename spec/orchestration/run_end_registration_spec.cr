require "spec"
require "file_utils"
require "log/spec"
require "../../src/orchestration/engine"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"
require "../../src/orchestration/fork/executor"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/platform/store/store"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/tools/executor"
require "../../src/channels/registry"

class RerAppendTool < ::Sebas::Tools::Tool
  getter calls = 0
  property? fail_after_append = false

  def initialize
    super("rer.append", "append a transcript row to the run session",
      ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls += 1
    ctx.store.append_transcript(ctx.session_key, "system", args["text"]?.try(&.as_s?) || "row")
    if @fail_after_append
      return ::Sebas::Tools::ToolResult.fail("intentional failure", "intentional", ::Sebas::Tools::ErrorCategory::Permanent)
    end
    ::Sebas::Tools::ToolResult.success("appended")
  end
end

class RerFailingLifecycle < ::Sebas::Sessions::Lifecycle::Store
  def touch(session_key : String, agent_id : String, kind : String = "user",
            fork_id : String? = nil, conversation_type : String? = nil) : Nil
    raise "lifecycle touch down"
  end
end

def rer_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-rer-spec", Random::Secure.hex(5)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def rer_config(scribe_disabled : Bool = false) : ::Sebas::Platform::Config::Config
  scribe = scribe_disabled ? "  scribe:\n    model: fake/chat\n    compaction:\n      idle: {enabled: false}\n" : "  scribe:\n    model: fake/chat\n"
  ::Sebas::Platform::Config::Loader.from_content(
    "agents:\n  main:\n    model: fake/chat\n#{scribe}")
end

def rer_workflow(id : String = "rer-wf", agent : String? = nil,
                 trigger_type : String = "cron",
                 compaction : ::Sebas::Orchestration::DSL::CompactionPolicy? = nil,
                 with_action : Bool = false) : ::Sebas::Orchestration::DSL::Workflow
  actions = with_action ? [
    ::Sebas::Orchestration::DSL::Action.new("a0", "rer.append", %({"text":"row"}), "", "", "", 300),
  ] : [] of ::Sebas::Orchestration::DSL::Action
  trigger = if trigger_type == "cron"
              ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", "")
            else
              ::Sebas::Orchestration::DSL::Trigger.new(trigger_type, "", "hooks/#{id}")
            end
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true, trigger, actions, nil, agent, nil, compaction)
end

def rer_turn_workflow(id : String = "rer-turn", agent : String? = nil,
                      compaction : ::Sebas::Orchestration::DSL::CompactionPolicy? = nil) : ::Sebas::Orchestration::DSL::Workflow
  actions = [
    ::Sebas::Orchestration::DSL::Action.new("a0", "agent.turn", %({"prompt":"hi"}), "", "", "", 300),
  ]
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true,
    ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", ""), actions, nil, agent, nil, compaction)
end

def rer_engine(store, lifecycle, registry : ::Sebas::Tools::Registry,
               with_lifecycle : Bool = true) : ::Sebas::Orchestration::Engine
  executor = ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new)
  ::Sebas::Orchestration::Engine.new(store, executor, lifecycle: with_lifecycle ? lifecycle : nil)
end

def rer_wait(timeout : ::Time::Span = 3.seconds, &block : -> Bool) : Bool
  deadline = ::Time.instant + timeout
  until block.call
    return false if ::Time.instant >= deadline
    sleep 10.milliseconds
  end
  true
end

def rer_with_config(yaml : String? = nil, &)
  source = yaml || "agents:\n  main:\n    model: fake/chat\n"
  previous = ::Sebas::Platform::Config::CURRENT.get
  ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(source))
  yield
ensure
  ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
end

module Sebas
  describe "run 起始登记（M11.7-WP2 #1213 子项 A，契约 §4.2）" do
    it "E9 start 对归属会话登记并开 open 段；重复投递不刷新 last_active_at" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-e9")
          engine.register(wf)
          run_id = engine.start(wf, "evt-e9")
          run_id.should_not be_nil
          row = lifecycle.get("agent:main:engine:orchestration")
          row.should_not be_nil
          row.try(&.agent_id).should eq("main")
          row.try(&.kind).should eq("user")
          store.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true

          before = lifecycle.get("agent:main:engine:orchestration").try(&.last_active_at)
          sleep 5.milliseconds
          engine.start(wf, "evt-e9").should be_nil
          lifecycle.get("agent:main:engine:orchestration").try(&.last_active_at).should eq(before)
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E10 workflow.agent 非 main 时 sessions.agent_id 取 workflow agent；空白回落 main" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config("agents:\n  main:\n    model: fake/chat\n  scribe:\n    model: fake/chat\n") do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-e10", agent: "scribe")
          engine.register(wf)
          run_id = engine.start(wf, "evt-e10")
          run_id.should_not be_nil
          row = lifecycle.get("agent:scribe:engine:orchestration")
          row.should_not be_nil
          row.try(&.agent_id).should eq("scribe")
          store.open_topic_segment("agent:scribe:engine:orchestration").should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true

          blank = rer_workflow("rer-e10-blank", agent: "   ")
          engine.register(blank)
          blank_run = engine.start(blank, "evt-e10-blank")
          blank_run.should_not be_nil
          rer_wait { store.task_status?(blank_run.to_s) == "done" }.should be_true
          lifecycle.get("agent:main:engine:orchestration").try(&.agent_id).should eq("main")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E11 workflow 级关闭：seal_on_run_end=false 不登记、不封口；true 登记" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          off = rer_workflow("rer-e11-off",
            compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(false))
          engine.register(off)
          run_id = engine.start(off, "evt-e11-off")
          run_id.should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          lifecycle.get("agent:main:engine:orchestration").should be_nil
          store.open_topic_segment("agent:main:engine:orchestration").should be_nil

          on = rer_workflow("rer-e11-on",
            compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(true))
          engine.register(on)
          on_run = engine.start(on, "evt-e11-on")
          on_run.should_not be_nil
          rer_wait { store.task_status?(on_run.to_s) == "done" }.should be_true
          lifecycle.get("agent:main:engine:orchestration").should_not be_nil
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E12 agent 级 compaction enabled=false 不登记；其他 agent 不受影响" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config(
          "agents:\n  main:\n    model: fake/chat\n  scribe:\n    model: fake/chat\n    compaction:\n      idle: {enabled: false}\n") do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          scribe = rer_workflow("rer-e12-scribe", agent: "scribe")
          engine.register(scribe)
          run_id = engine.start(scribe, "evt-e12-scribe")
          run_id.should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          lifecycle.get("agent:scribe:engine:orchestration").should be_nil
          store.open_topic_segment("agent:scribe:engine:orchestration").should be_nil

          main = rer_workflow("rer-e12-main")
          engine.register(main)
          main_run = engine.start(main, "evt-e12-main")
          main_run.should_not be_nil
          rer_wait { store.task_status?(main_run.to_s) == "done" }.should be_true
          lifecycle.get("agent:main:engine:orchestration").should_not be_nil
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E13 显式传入对话会话键：不登记、不开段" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-e13")
          engine.register(wf)
          convo = "agent:main:tui:dm:user"
          run_id = engine.start(wf, "evt-e13", ctx_session: convo)
          run_id.should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          lifecycle.get(convo).should be_nil
          store.open_topic_segment(convo).should be_nil
          lifecycle.get("agent:main:engine:orchestration").should be_nil
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "replay 与 resume_interrupted 登记；run_sync 不登记" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-replay")
          engine.register(wf)

          sync_result = engine.run_sync(wf, "evt-sync")
          sync_result.ok?.should be_true
          lifecycle.get("agent:main:engine:orchestration").should be_nil
          store.open_topic_segment("agent:main:engine:orchestration").should be_nil

          replay_id = engine.replay(wf, "run:rer-replay:evt-replay:replay:1",
            "run:rer-replay:evt-replay", 1, "evt-replay")
          replay_id.should_not be_nil
          row = lifecycle.get("agent:main:engine:orchestration")
          row.should_not be_nil
          row.try(&.agent_id).should eq("main")
          store.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
          rer_wait { store.task_status?(replay_id.to_s) == "done" }.should be_true

          # 用独立库验证 resume_interrupted 在续跑段开头登记（避免受上面 replay 行影响）
          store2, lifecycle2, dir2 = rer_env
          begin
            rer_with_config do
              engine2 = rer_engine(store2, lifecycle2, ::Sebas::Tools::Registry.new)
              wf2 = rer_workflow("rer-resume")
              engine2.register(wf2)
              run_id = "run:rer-resume:evt-resume"
              store2.record_intent(run_id, "workflow_run", "rer-resume")
              store2.finish_intent(run_id, "dispatched")
              store2.create_task(run_id, "run",
                payload: %({"workflow":"rer-resume","session":"agent:main:engine:orchestration"}))
              engine2.resume_interrupted.should eq(1)
              store2.task(run_id).status.should eq("done")
              lifecycle2.get("agent:main:engine:orchestration").should_not be_nil
              store2.open_topic_segment("agent:main:engine:orchestration").should_not be_nil
            end
          ensure
            store2.close
            FileUtils.rm_rf(dir2)
          end
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "lifecycle 未装配不登记且 run 正常；登记失败只记 warn 不改变 run 启动" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          no_lc = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new, with_lifecycle: false)
          wf = rer_workflow("rer-no-lc")
          no_lc.register(wf)
          run_id = no_lc.start(wf, "evt-no-lc")
          run_id.should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          lifecycle.get("agent:main:engine:orchestration").should be_nil

          bad_lifecycle = RerFailingLifecycle.new(store, dir)
          engine = rer_engine(store, bad_lifecycle, ::Sebas::Tools::Registry.new)
          wf2 = rer_workflow("rer-bad-lc")
          engine.register(wf2)
          ::Log.capture("sebas.orchestration.engine", :warn) do |logs|
            bad_run = engine.start(wf2, "evt-bad-lc")
            bad_run.should_not be_nil
            rer_wait { store.task_status?(bad_run.to_s) == "done" }.should be_true
            logs.check(:warn, /run start session touch skipped/)
          end
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "终态单一出口：回执先、封口后；回执异常不阻断封口，封口异常只 warn" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-terminal-order")
          engine.register(wf)
          events = [] of String
          engine.on_run_terminal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            events << "report"
            nil
          end
          engine.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            events << "seal"
            nil
          end
          run_id = engine.start(wf, "evt-terminal-order")
          run_id.should_not be_nil
          rer_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          events.should eq(["report", "seal"])

          # 回执抛错：封口仍执行，run 仍 done
          isolated = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          isolated.register(wf)
          seal_called = false
          isolated.on_run_terminal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            raise "report hook boom"
          end
          isolated.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            seal_called = true
            nil
          end
          iso_run = isolated.start(wf, "evt-terminal-report-raise")
          iso_run.should_not be_nil
          rer_wait { store.task_status?(iso_run.to_s) == "done" }.should be_true
          seal_called.should be_true

          # 封口抛错：run 仍 done、回执已执行，只记 warn
          failing = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          failing.register(wf)
          report_called = false
          failing.on_run_terminal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            report_called = true
            nil
          end
          failing.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, _s : String, _st : String, _fa : String?, _e : String?) do
            raise "seal hook boom"
          end
          ::Log.capture("sebas.orchestration.engine", :warn) do |logs|
            fail_run = failing.start(wf, "evt-terminal-seal-raise")
            fail_run.should_not be_nil
            rer_wait { store.task_status?(fail_run.to_s) == "done" }.should be_true
            logs.check(:warn, /run terminal seal hook failed/)
          end
          report_called.should be_true
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "封口回调收到本次执行内存 ctx_session（回读不派生），重放/续跑各自一次" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_workflow("rer-terminal-ctx", with_action: false)
          engine.register(wf)
          seen = [] of {String, String, String}
          engine.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, run_id : String, ctx : String, status : String, _fa : String?, _e : String?) do
            seen << {run_id, ctx, status}
            nil
          end
          explicit_hook = "agent:main:hooks:webhook:rer-explicit"
          run_id = engine.start(wf, "evt-terminal-ctx", ctx_session: explicit_hook)
          run_id.should_not be_nil
          rer_wait { seen.size == 1 }.should be_true
          seen.first.should eq({"run:rer-terminal-ctx:evt-terminal-ctx", explicit_hook, "done"})

          # 重复投递不触发第二次终态评估
          engine.start(wf, "evt-terminal-ctx", ctx_session: explicit_hook).should be_nil
          sleep 20.milliseconds
          seen.size.should eq(1)

          # 重放 run 各自封口（回调带同一内存 ctx_session、不同 run id）
          replay_id = engine.replay(wf, "run:rer-terminal-ctx:evt-terminal-ctx:replay:1",
            "run:rer-terminal-ctx:evt-terminal-ctx", 1, "evt-terminal-ctx",
            ctx_session: explicit_hook)
          replay_id.should_not be_nil
          rer_wait { seen.size == 2 }.should be_true
          seen.last.should eq({"run:rer-terminal-ctx:evt-terminal-ctx:replay:1", explicit_hook, "done"})

          # 崩溃后续跑的同一 run 到达终态只回调一次（再次 resume 为 0）
          store2, lifecycle2, dir2 = rer_env
          begin
            rer_with_config do
              engine2 = rer_engine(store2, lifecycle2, ::Sebas::Tools::Registry.new)
              engine2.register(wf)
              resumed_seen = [] of {String, String}
              engine2.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, rid : String, ctx : String, _status : String, _fa : String?, _e : String?) do
                resumed_seen << {rid, ctx}
                nil
              end
              resume_run = "run:rer-terminal-ctx:evt-resume-terminal"
              store2.record_intent(resume_run, "workflow_run", "rer-terminal-ctx")
              store2.finish_intent(resume_run, "dispatched")
              store2.create_task(resume_run, "run",
                payload: %({"workflow":"rer-terminal-ctx","session":"#{explicit_hook}"}))
              engine2.resume_interrupted.should eq(1)
              engine2.resume_interrupted.should eq(0)
              resumed_seen.size.should eq(1)
              resumed_seen.first.should eq({resume_run, explicit_hook})
            end
          ensure
            store2.close
            FileUtils.rm_rf(dir2)
          end
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E4 agent.turn workflow 以新键登记并封口；seal_on_run_end=false 不登记不封口" do
      store, lifecycle, dir = rer_env
      begin
        rer_with_config do
          engine = rer_engine(store, lifecycle, ::Sebas::Tools::Registry.new)
          wf = rer_turn_workflow("rer-e4-turn")
          engine.register(wf)
          seen = [] of {String, String}
          engine.on_run_terminal_seal = ->(_wf : ::Sebas::Orchestration::DSL::Workflow, _run_id : String, ctx : String, status : String, _fa : String?, _e : String?) do
            seen << {ctx, status}
            nil
          end
          run_id = engine.start(wf, "evt-e4-turn")
          run_id.should_not be_nil
          # WP1 尚未接执行体：agent.turn 在通用执行器查无此工具、run 以 failed 收口属预期；
          # 起始登记与终态封口回调均已按新派生键发生。
          rer_wait { store.task_status?(run_id.to_s) == "failed" }.should be_true
          new_key = "agent:main:engine:workflow:rer-e4-turn"
          row = lifecycle.get(new_key)
          row.should_not be_nil
          row.try(&.agent_id).should eq("main")
          row.try(&.kind).should eq("user")
          store.open_topic_segment(new_key).should_not be_nil
          lifecycle.get("agent:main:engine:orchestration").should be_nil
          rer_wait { seen.size == 1 }.should be_true
          seen.first.should eq({new_key, "failed"})

          off = rer_turn_workflow("rer-e4-off",
            compaction: ::Sebas::Orchestration::DSL::CompactionPolicy.new(false))
          engine.register(off)
          off_run = engine.start(off, "evt-e4-off")
          off_run.should_not be_nil
          rer_wait { store.task_status?(off_run.to_s) == "failed" }.should be_true
          lifecycle.get("agent:main:engine:workflow:rer-e4-off").should be_nil
          store.open_topic_segment("agent:main:engine:workflow:rer-e4-off").should be_nil
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
