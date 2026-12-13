require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 取消触发工具：动作执行中登记取消标记——模拟「运行中人来中止」，
# 用于验证引擎在下一个动作边界停下而当前动作跑完（不可逆动作不打断）。
class CancelOnRunTool < ::Sebas::Tools::Tool
  getter calls = [] of String
  @mutex = Mutex.new

  def initialize(@cancellations : ::Sebas::Orchestration::RunCancellations)
    super("cancel.now", "requests cooperative cancel", ::Sebas::Tools::ReplaySemantics::Safe,
      ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @mutex.synchronize { @calls << ctx.event_id }
    @cancellations.request(ctx.event_id) # ctx.event_id 在引擎口径即 run_id
    ::Sebas::Tools::ToolResult.success("cancel requested")
  end

  def count : Int32
    @mutex.synchronize { @calls.size }
  end
end

def rc_store
  dir = Path[Dir.tempdir, "sebas-run-cancel", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rc_workflow(id : String, actions : Array(::Sebas::Orchestration::DSL::Action))
  ::Sebas::Orchestration::DSL::Workflow.new(id, "spec", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"), actions, nil)
end

def rc_action(id : String, tool : String = "cancel.now")
  ::Sebas::Orchestration::DSL::Action.new(id, tool, "{}", "", "", "", 300)
end

module Sebas
  describe "runs.cancel 协作式取消 (M9.2-WP3 #710)" do
    it "取消后不再开始新动作，当前动作跑完，终态 stopped 且 ledger 记 run.cancelled" do
      store = rc_store
      cancellations = ::Sebas::Orchestration::RunCancellations.new
      tool = CancelOnRunTool.new(cancellations)
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store,
        ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new),
        "engine", ::Sebas::Orchestration::Ledger.new(store),
        cancellations: cancellations)
      wf = rc_workflow("wf-cancel", [rc_action("a0"), rc_action("a1"), rc_action("a2")])

      result = engine.run_sync(wf, "evt-cancel-1")
      result.ok?.should be_false

      run_id = "run:wf-cancel:evt-cancel-1"
      store.task_status?(run_id).should eq("stopped")
      # 第一个动作跑完（含取消登记），后续动作一个都没开始
      tool.count.should eq(1)
      store.ledger_replay(run_id).map(&.kind).should contain("run.cancelled")
      cancellations.cancelled?(run_id).should be_false # 终态后清理标记
    end

    it "执行前已登记取消：不执行任何动作，直接 stopped" do
      store = rc_store
      cancellations = ::Sebas::Orchestration::RunCancellations.new
      registry = ::Sebas::Tools::Registry.new
      cancel_tool = CancelOnRunTool.new(cancellations)
      registry.register(cancel_tool)
      engine = ::Sebas::Orchestration::Engine.new(store,
        ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new),
        cancellations: cancellations)
      wf = rc_workflow("wf-pre", [rc_action("a0")])
      cancellations.request("run:wf-pre:evt-pre-1")

      engine.run_sync(wf, "evt-pre-1").ok?.should be_false
      store.task_status?("run:wf-pre:evt-pre-1").should eq("stopped")
      cancel_tool.count.should eq(0)
    end

    it "命令：run 不存在 404；已终态幂等回当前状态" do
      store = rc_store
      writer = ::Sebas::Admin::Service::RunCancelWriter.new(
        store, ::Sebas::Orchestration::RunCancellations.new, nil)

      writer.cancel("run:missing:evt", false).status.should eq(404)

      store.create_task("run:wf-term:evt", "run")
      store.stop_task("run:wf-term:evt", "manual")
      result = writer.cancel("run:wf-term:evt", false)
      result.status.should eq(200)
      result.payload.try(&.["status"].as_s).should eq("stopped")
      store.ledger_replay("run:wf-term:evt").map(&.kind).should_not contain("run.cancel_requested")
    end

    it "命令：协作取消登记标记并记 run.cancel_requested，重复请求幂等" do
      store = rc_store
      cancellations = ::Sebas::Orchestration::RunCancellations.new
      events = [] of String
      writer = ::Sebas::Admin::Service::RunCancelWriter.new(store, cancellations,
        ->(_task : String, event : String, _payload : String) { events << event; nil })

      store.create_task("run:wf-run:evt", "run")
      first = writer.cancel("run:wf-run:evt", false)
      first.status.should eq(200)
      first.payload.try(&.["status"].as_s).should eq("cancel_requested")
      cancellations.cancelled?("run:wf-run:evt").should be_true

      writer.cancel("run:wf-run:evt", false).status.should eq(200)
      events.should eq(["run.cancel_requested"]) # 第二次不重复记账
    end

    it "命令：force 走 outcome_unknown 并明写副作用未知" do
      store = rc_store
      events = [] of String
      writer = ::Sebas::Admin::Service::RunCancelWriter.new(
        store, ::Sebas::Orchestration::RunCancellations.new,
        ->(_task : String, event : String, _payload : String) { events << event; nil })

      run_id = "run:wf-force:evt"
      store.create_task(run_id, "run")
      result = writer.cancel(run_id, true)
      result.status.should eq(200)
      payload = result.payload
      payload.try(&.["status"].as_s).should eq("outcome_unknown")
      payload.try(&.["outcome_unknown"].as_bool).should be_true
      payload.try(&.["note"].as_s).to_s.should contain("副作用未知")
      events.should eq(["run.cancel_forced"])
      store.task_result(run_id).to_s.should contain("outcome_unknown")
    end
  end
end
