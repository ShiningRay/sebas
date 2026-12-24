require "spec"
require "file_utils"
require "../../src/orchestration/engine"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"
require "../../src/orchestration/fork/executor"
require "../../src/orchestration/run_end_compaction"
require "../../src/sessions/compaction/run_terminal_sealer"
require "../../src/platform/config/loader"
require "../../src/platform/config/reload"
require "../../src/platform/store/store"
require "../../src/sessions/lifecycle/lifecycle"
require "../../src/tools/executor"
require "../../src/channels/registry"

class RetpAppendTool < ::Sebas::Tools::Tool
  getter calls = 0
  property? fail_after_append = false
  property after_append : Proc(Nil)? = nil

  def initialize
    super("retp.append", "append a transcript row then maybe fail",
      ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @calls += 1
    ctx.store.append_transcript(ctx.session_key, "system", "retp row #{@calls}")
    @after_append.try(&.call)
    if @fail_after_append
      return ::Sebas::Tools::ToolResult.fail("retp failure", "retp_failed", ::Sebas::Tools::ErrorCategory::Permanent)
    end
    ::Sebas::Tools::ToolResult.success("appended")
  end
end

class RetpFixedCompactor < ::Sebas::Sessions::Compaction::SessionCompactor
  getter calls = 0

  def compact(session_key : String, transcript : Array(String)) : ::Sebas::Sessions::Compaction::CompactionResult
    @calls += 1
    ::Sebas::Sessions::Compaction::CompactionResult.new("retp 摘要", 8, 0)
  end
end

def retp_env : {::Sebas::Platform::Store::Store, ::Sebas::Sessions::Lifecycle::Store, Path}
  dir = Path[Dir.tempdir, "sebas-retp-spec", Random::Secure.hex(5)]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  lifecycle = ::Sebas::Sessions::Lifecycle::Store.new(store, dir)
  {store, lifecycle, dir}
end

def retp_workflow(id : String, tool_name : String = "retp.append", actions : Int32 = 1) : ::Sebas::Orchestration::DSL::Workflow
  list = (0...actions).map do |i|
    ::Sebas::Orchestration::DSL::Action.new("a#{i}", tool_name, "{}", "", "", "", 300)
  end
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true,
    ::Sebas::Orchestration::DSL::Trigger.new("cron", "0 9 * * *", ""), list, nil)
end

def retp_engine(store, lifecycle, tool : RetpAppendTool) : ::Sebas::Orchestration::Engine
  registry = ::Sebas::Tools::Registry.new
  registry.register(tool)
  ::Sebas::Orchestration::Engine.new(store,
    ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new),
    lifecycle: lifecycle)
end

def retp_wire(engine : ::Sebas::Orchestration::Engine, store, lifecycle,
              compactor : RetpFixedCompactor) : Array(String)
  outcomes = [] of String
  engine.on_run_terminal_seal = ->(wf : ::Sebas::Orchestration::DSL::Workflow, _run : String, ctx : String, _status : String, _fa : String?, _e : String?) do
    config = ::Sebas::Platform::Config::CURRENT.get
    if ::Sebas::Orchestration::RunEndCompaction.applicable?(wf, ctx, config)
      settings = ::Sebas::Sessions::Compaction::Settings.resolve(
        config, ::Sebas::Orchestration::RunEndCompaction.agent_id(wf))
      result = ::Sebas::Sessions::Compaction::RunTerminalSealer.new(store, lifecycle).seal(
        ctx, settings.min_tokens, ::Sebas::Sessions::Compaction::CompactionRunner.new, compactor)
      outcomes << result.outcome
    end
    nil
  end
  outcomes
end

def retp_wait(timeout : ::Time::Span = 5.seconds, &block : -> Bool) : Bool
  deadline = ::Time.instant + timeout
  until block.call
    return false if ::Time.instant >= deadline
    sleep 10.milliseconds
  end
  true
end

def retp_with_config(&)
  previous = ::Sebas::Platform::Config::CURRENT.get
  ::Sebas::Platform::Config::CURRENT.set(::Sebas::Platform::Config::Loader.from_content(<<-YAML))
    agents:
      main:
        model: fake/chat
        compaction:
          idle: {min_tokens: 1}
          token: {enabled: false}
    YAML
  yield
ensure
  ::Sebas::Platform::Config::CURRENT.set(previous.as(::Sebas::Platform::Config::Config))
end

module Sebas
  describe "run 终态三态封口与失败注入（M11.7-WP2 #1213，契约 E3/E15）" do
    key = "agent:main:engine:orchestration"

    it "E3 failed：动作写回后失败，终态封口恰一次" do
      store, lifecycle, dir = retp_env
      begin
        retp_with_config do
          tool = RetpAppendTool.new
          tool.fail_after_append = true
          compactor = RetpFixedCompactor.new
          engine = retp_engine(store, lifecycle, tool)
          outcomes = retp_wire(engine, store, lifecycle, compactor)
          wf = retp_workflow("retp-failed")
          engine.register(wf)
          run_id = engine.start(wf, "evt-failed")
          run_id.should_not be_nil
          retp_wait { store.task_status?(run_id.to_s) == "failed" }.should be_true
          retp_wait { outcomes.size == 1 }.should be_true
          outcomes.should eq(["sealed"])
          compactor.calls.should eq(1)
          sealed = store.sealed_topic_segments(key, 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("retp 摘要")
          sealed.first.last_transcript_id.should eq(store.last_transcript_id(key))
          store.open_topic_segment(key).should be_nil
          lifecycle.get(key).try(&.status).should eq("dormant")
          tool.calls.should eq(1)
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "E3 stopped：动作间取消，已写回内容在 stopped 终态封口恰一次" do
      store, lifecycle, dir = retp_env
      begin
        retp_with_config do
          tool = RetpAppendTool.new
          compactor = RetpFixedCompactor.new
          engine = retp_engine(store, lifecycle, tool)
          outcomes = retp_wire(engine, store, lifecycle, compactor)
          wf = retp_workflow("retp-stopped", actions: 2)
          engine.register(wf)
          run_id = "run:retp-stopped:evt-stopped"
          tool.after_append = -> { engine.cancellations.request(run_id); nil }
          started = engine.start(wf, "evt-stopped")
          started.should_not be_nil
          retp_wait { store.task_status?(started.to_s) == "stopped" }.should be_true
          retp_wait { outcomes.size == 1 }.should be_true
          outcomes.should eq(["sealed"])
          compactor.calls.should eq(1)
          tool.calls.should eq(1)
          sealed = store.sealed_topic_segments(key, 5)
          sealed.size.should eq(1)
          sealed.first.summary_text.should eq("retp 摘要")
          store.open_topic_segment(key).should be_nil
          lifecycle.get(key).try(&.status).should eq("dormant")
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end

    it "登记缺失时终态：无 open 段返回 no_open_segment，不失败、不落段" do
      store, lifecycle, dir = retp_env
      begin
        retp_with_config do
          tool = RetpAppendTool.new
          compactor = RetpFixedCompactor.new
          # 模拟登记缺失：engine 无 lifecycle（不登记），终态仍走同一封口入口
          registry = ::Sebas::Tools::Registry.new
          registry.register(tool)
          engine = ::Sebas::Orchestration::Engine.new(store,
            ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
          outcomes = retp_wire(engine, store, lifecycle, compactor)
          wf = retp_workflow("retp-no-reg")
          engine.register(wf)
          run_id = engine.start(wf, "evt-no-reg")
          run_id.should_not be_nil
          retp_wait { store.task_status?(run_id.to_s) == "done" }.should be_true
          retp_wait { outcomes.size == 1 }.should be_true
          outcomes.should eq(["no_open_segment"])
          compactor.calls.should eq(0)
          store.sealed_topic_segments(key, 5).should be_empty
          store.open_topic_segment(key).should be_nil
          tool.calls.should eq(1)
        end
      ensure
        store.close
        FileUtils.rm_rf(dir)
      end
    end
  end
end
