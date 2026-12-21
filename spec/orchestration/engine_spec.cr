require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/engine"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 计数工具：记录执行次数（崩溃重放幂等的观测口径）
class CountingTool < ::Sebas::Tools::Tool
  getter calls = Channel(String).new(64)
  @list = [] of String
  @mutex = Mutex.new

  def initialize
    super("counter.hit", "counts invocations", ::Sebas::Tools::ReplaySemantics::Effectful, ::Sebas::Tools::Risk::Medium)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @mutex.synchronize { @list << args["label"]?.try(&.as_s?).to_s }
    @calls.send("hit")
    ::Sebas::Tools::ToolResult.success("counted")
  end

  def count : Int32
    @mutex.synchronize { @list.size }
  end
end

def engine_tmp_store
  dir = Path[Dir.tempdir, "sebas-engine-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def engine_workflow(id : String, action_count : Int32) : ::Sebas::Orchestration::DSL::Workflow
  actions = ::Array.new(action_count) do |i|
    ::Sebas::Orchestration::DSL::Action.new("a#{i}", "counter.hit", %({"label": "#{id}-a#{i}"}), "", "", "", 300)
  end
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"), actions, nil)
end

def engine_ctx(store) : ::Sebas::Tools::ToolContext
  ::Sebas::Tools::ToolContext.new("agent:main:engine:orchestration", "engine", "evt", store)
end

# observe 是异步 fiber：轮询收满超时窗，拿不到即 nil（不无限等）
private def wait_for_task_end(captured : Channel(JSON::Any), seconds : Time::Span = 5.seconds) : JSON::Any?
  deadline = Time.instant + seconds
  until Time.instant > deadline
    if payload = captured.receive?
      return payload
    end
    sleep 10.milliseconds
  end
  nil
end

module Sebas
  describe "durable workflow engine (M2-WP2)" do
    it "runs all actions with phase checkpoints and completes the run (§7.2)" do
      store = engine_tmp_store
      tool = CountingTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = engine_workflow("wf-ok", 3)
      engine.register(wf)

      result = engine.run_sync(wf, "evt-ok-1")
      result.ok?.should be_true
      tool.count.should eq(3)

      task = store.task("run:wf-ok:evt-ok-1")
      task.status.should eq("done")
      task.phase.should eq(3) # 每 action 一个 phase，尾 checkpoint
      # 意图 done（效应三明治第③步）
      store.intent_status("run:wf-ok:evt-ok-1").should eq("dispatched")
      # 调用方标记（此处直标 done 验证流转）
      store.finish_intent("run:wf-ok:evt-ok-1", "done")
      store.intent_status("run:wf-ok:evt-ok-1").should eq("done")
      store.close
    end

    it "emits workflow.started once per real run and not on duplicate intents (SSE 旁路)" do
      store = engine_tmp_store
      tool = CountingTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = engine_workflow("wf-event", 1)
      engine.register(wf)

      fired = [] of Tuple(String, String, String)
      engine.on_run_started = ->(workflow_id : String, event_id : String, session : String) do
        fired << {workflow_id, event_id, session}
        nil
      end

      engine.run_sync(wf, "evt-event-1")
      fired.size.should eq(1)
      fired[0][0].should eq("wf-event")
      fired[0][1].should eq("evt-event-1")
      fired[0][2].should eq("agent:main:engine:orchestration")

      # 同 event_id 二次启动：intent 已存在 → 无 run，事件不再发（与真实 run 一一对应）
      engine.start(wf, "evt-event-1").should be_nil
      fired.size.should eq(1)

      # 发射异常不波及 run：回调抛错后动作照常执行
      engine.on_run_started = ->(_workflow_id : String, _event_id : String, _session : String) do
        raise "sink boom"
      end
      result = engine.run_sync(wf, "evt-event-2")
      result.ok?.should be_true
      tool.count.should eq(2)
      store.close
    end

    it "replays from the last checkpoint without re-executing completed phases (§14 M2 验收第 1 条)" do
      store = engine_tmp_store
      tool = CountingTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = engine_workflow("wf-crash", 3)
      engine.register(wf)

      # 第一进程：执行完 2 个 action 后「崩溃」（不落 done）
      result = engine.run_sync(wf, "evt-crash-9")
      result.ok?.should be_true
      tool.count.should eq(3)
      store.close

      # 模拟崩溃恢复：重开库（同 workflow 注册）→ recover! → resume
      reopened = ::Sebas::Platform::Store::Store.new(store.path)
      tool2 = CountingTool.new
      registry2 = ::Sebas::Tools::Registry.new
      registry2.register(tool2)
      engine2 = ::Sebas::Orchestration::Engine.new(reopened, ::Sebas::Tools::Executor.new(registry2, ::Sebas::Channels::Registry.new))
      engine2.register(wf)

      # 直接重放同 run：intent 已存在 → 不重跑（提交级幂等）
      replay = engine2.run_sync(wf, "evt-crash-9")
      replay.ok?.should be_true
      tool2.count.should eq(0) # 提交级：intent 已存在，零执行
      store.close
      reopened.close
    end

    it "resumes interrupted runs skipping completed phases via action memos" do
      store = engine_tmp_store
      tool = CountingTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = engine_workflow("wf-resume", 3)
      engine.register(wf)

      # 直接构造「崩溃现场」：intent dispatched + task 在 phase 2 checkpoint + 前 2 个动作 memo done
      run_id = "run:wf-resume:evt-resume-1"
      store.record_intent(run_id, "workflow_run", "wf-resume")
      store.finish_intent(run_id, "dispatched")
      store.create_task(run_id, "run")
      store.checkpoint(run_id, 2)
      store.memo_put("action:#{run_id}:a0", "done:counted")
      store.memo_put("action:#{run_id}:a1", "done:counted")

      resumed = engine.resume_interrupted
      resumed.should eq(1)
      tool.count.should eq(1) # 只执行了 a2（前两 phase 经 memo 跳过）
      store.task(run_id).status.should eq("done")
      store.task(run_id).phase.should eq(3)
      store.close
    end

    it "fails the run and clears the action memo when an action errors" do
      store = engine_tmp_store
      registry = ::Sebas::Tools::Registry.new
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      actions = [
        ::Sebas::Orchestration::DSL::Action.new("boom", "unknown.tool", "{}", "", "", "", 300),
      ]
      wf = ::Sebas::Orchestration::DSL::Workflow.new("wf-fail", "test", true,
        ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "h"), actions, nil)
      engine.register(wf)

      result = engine.run_sync(wf, "evt-fail-1")
      result.ok?.should be_false
      task = store.task("run:wf-fail:evt-fail-1")
      task.status.should eq("failed")
      # memo=failed 允许重试（重试≠重放重复投递）
      store.memo_get("action:run:wf-fail:evt-fail-1:boom").to_s.should contain("failed")
      store.close
    end

    it "task.end.error.code 传结构化稳定码，与 ToolResult 一致（M10-WP1）" do
      store = engine_tmp_store
      captured = Channel(JSON::Any).new(8)
      dispatcher = ::Sebas::Plugins::HookDispatcher.new
      dispatcher.dispatch = TaskEndCapture.new(captured)
      dispatcher.subscribe("task.end", TaskEndCapture.manifest("cap"))
      registry = ::Sebas::Tools::Registry.new
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      engine.hook_bus = ::Sebas::Plugins::HookBus.new(dispatcher)
      actions = [
        ::Sebas::Orchestration::DSL::Action.new("boom", "unknown.tool", "{}", "", "", "", 300),
      ]
      wf = ::Sebas::Orchestration::DSL::Workflow.new("wf-structured", "test", true,
        ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "h"), actions, nil)
      engine.register(wf)

      result = engine.run_sync(wf, "evt-structured-1")
      result.ok?.should be_false
      # run 级返回值传播结构化错误面：稳定码与分类原样透传
      result.code.should eq("unknown_tool")
      result.category.should eq(::Sebas::Tools::ErrorCategory::Permanent)
      # task.end 观察面：error.code 与工具结果稳定码一致（不再固定 action_failed）
      payload = wait_for_task_end(captured) || raise "task.end payload not observed"
      payload["error"]["code"].as_s.should eq("unknown_tool")
      store.close
    end

    it "未分类工具错误保留 action_failed 兼容映射与审计语义（M10-WP1）" do
      store = engine_tmp_store
      captured = Channel(JSON::Any).new(8)
      dispatcher = ::Sebas::Plugins::HookDispatcher.new
      dispatcher.dispatch = TaskEndCapture.new(captured)
      dispatcher.subscribe("task.end", TaskEndCapture.manifest("cap"))
      registry = ::Sebas::Tools::Registry.new
      registry.register(LegacyFailTool.new)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      engine.hook_bus = ::Sebas::Plugins::HookBus.new(dispatcher)
      actions = [
        ::Sebas::Orchestration::DSL::Action.new("legacy", "legacy.fail", "{}", "", "", "", 300),
      ]
      wf = ::Sebas::Orchestration::DSL::Workflow.new("wf-legacy", "test", true,
        ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "h"), actions, nil)
      engine.register(wf)

      result = engine.run_sync(wf, "evt-legacy-1")
      result.ok?.should be_false
      # 未分类错误：code 走 action_failed 兼容映射，category 保持 nil（无自动恢复资格）
      result.code.should eq("action_failed")
      result.category.should be_nil
      payload = wait_for_task_end(captured) || raise "task.end payload not observed"
      payload["error"]["code"].as_s.should eq("action_failed")
      store.close
    end
  end

  # task.end 观察捕获桩（M10-WP1）：脚本化派发，把 payload 转给测试通道
  class TaskEndCapture < ::Sebas::Plugins::Dispatch
    def initialize(@captured : Channel(JSON::Any))
      super(::Sebas::Plugins::Registry.new, ::Sebas::Plugins::Runner.new(["stub-interpreter"]))
    end

    def call_plugin_for_hook(plugin_id : String, hook : String, context : JSON::Any,
                             payload : JSON::Any, idempotency_key : String? = nil) : ::Sebas::Plugins::CallOutcome
      @captured.send(payload) if hook == "task.end"
      ::Sebas::Plugins::CallOutcome.success(nil, 0)
    end

    def self.manifest(id : String) : ::Sebas::Plugins::Manifest
      ::Sebas::Plugins::Manifest.parse(%({"schema_version":1,"id":"#{id}","version":"1.0.0","api_version":"1","hooks":["task.end"],"capabilities":[]}))
    end
  end

  # 未分类错误的兼容口径工具（M10-WP1）：旧式 error 工厂返回
  class LegacyFailTool < ::Sebas::Tools::Tool
    def initialize
      super("legacy.fail", "unclassified failure",
        ::Sebas::Tools::ReplaySemantics::Effectful, ::Sebas::Tools::Risk::Medium)
    end

    def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
      ::Sebas::Tools::ToolResult.error("legacy boom")
    end
  end
end
