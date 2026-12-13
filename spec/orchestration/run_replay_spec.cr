require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 重放计数适配器（M9.2-WP4 #711）：记录 message.send 实际投递次数与幂等键。
class ReplayCountingAdapter < ::Sebas::Channels::ChannelAdapter
  getter sends = [] of String
  @mutex = Mutex.new

  def initialize
    super("email", "test-acc")
  end

  def start : Nil; end

  def stop : Nil; end

  def send(peer : String, content : String, idempotency_key : String? = nil) : ::Sebas::Channels::SendResult
    @mutex.synchronize do
      @sends << "#{peer}:#{content}:#{idempotency_key}"
      ::Sebas::Channels::SendResult.success("msg-#{@sends.size}")
    end
  end

  def send_count : Int32
    @mutex.synchronize { @sends.size }
  end
end

def replay_tmp_store
  dir = Path[Dir.tempdir, "sebas-replay-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def replay_wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

# message.send 动作，幂等键带 ${trigger.event_id} 模板（重放去重的观测点）
def replay_send_action(id : String, key : String) : ::Sebas::Orchestration::DSL::Action
  ::Sebas::Orchestration::DSL::Action.new(id, "message.send",
    %({"channel": "email", "account": "test-acc", "peer": "peer@example.com", "content": "hi"}), "effectful", key, "", 300)
end

def replay_workflow(id : String, action : ::Sebas::Orchestration::DSL::Action) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"), [action], nil)
end

def replay_engine(store, adapter) : ::Sebas::Orchestration::Engine
  channels = ::Sebas::Channels::Registry.new
  channels.register(adapter)
  tools = ::Sebas::Tools.default_registry(channels)
  ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(tools, channels),
    ledger: ::Sebas::Orchestration::Ledger.new(store))
end

module Sebas
  describe "runs.replay (M9.2-WP4 #711)" do
    it "rejects a non-terminal run with 409" do
      store = replay_tmp_store
      adapter = ReplayCountingAdapter.new
      engine = replay_engine(store, adapter)
      store.create_task("run:wf-rp:evt-live", "run")
      writer = ::Sebas::Admin::Service::RunReplayWriter.new(store, engine)

      result = writer.replay("run:wf-rp:evt-live", "tester")
      result.status.should eq(409)
      result.error.to_s.should contain("requires a terminal run")
      store.close
    end

    it "rejects an outcome_unknown run with 412 (precondition_failed)" do
      store = replay_tmp_store
      adapter = ReplayCountingAdapter.new
      engine = replay_engine(store, adapter)
      store.create_task("run:wf-rp:evt-u", "run")
      store.record_run_outcome_unknown("run:wf-rp:evt-u", %({"outcome": "outcome_unknown"}))
      writer = ::Sebas::Admin::Service::RunReplayWriter.new(store, engine)

      result = writer.replay("run:wf-rp:evt-u", "tester")
      result.status.should eq(412)
      result.error.to_s.should contain("outcome_unknown")
      store.close
    end

    it "rejects effectful actions without idempotency_key with 412" do
      store = replay_tmp_store
      adapter = ReplayCountingAdapter.new
      engine = replay_engine(store, adapter)
      wf = replay_workflow("wf-nokey", replay_send_action("notify", ""))
      engine.register(wf)
      engine.run_sync(wf, "evt-nokey")
      writer = ::Sebas::Admin::Service::RunReplayWriter.new(store, engine)

      result = writer.replay("run:wf-nokey:evt-nokey", "tester")
      result.status.should eq(412)
      result.error.to_s.should contain("without idempotency_key")
      adapter.send_count.should eq(1) # 只来自原始 run
      store.close
    end

    it "replays into <orig>:replay:<n> and dedupes message.send via expanded idempotency_key" do
      store = replay_tmp_store
      adapter = ReplayCountingAdapter.new
      engine = replay_engine(store, adapter)
      wf = replay_workflow("wf-rp", replay_send_action("notify", "notify:${trigger.event_id}"))
      engine.register(wf)
      ledger = ::Sebas::Orchestration::Ledger.new(store)
      writer = ::Sebas::Admin::Service::RunReplayWriter.new(store, engine,
        ->(task_id : String, event : String, payload : String) { ledger.append(task_id, event, payload) })

      engine.run_sync(wf, "evt-1").ok?.should be_true
      adapter.send_count.should eq(1)
      adapter.sends.first.ends_with?("notify:evt-1").should be_true

      first = writer.replay("run:wf-rp:evt-1", "tester")
      first.status.should eq(200)
      (first.payload || raise "missing replay payload")["run_id"].as_s.should eq("run:wf-rp:evt-1:replay:1")
      replay_wait_for { store.task_status?("run:wf-rp:evt-1:replay:1") == "done" }.should be_true
      adapter.send_count.should eq(1) # 同幂等键：memo done → 不重发

      second = writer.replay("run:wf-rp:evt-1", "tester")
      second.status.should eq(200)
      (second.payload || raise "missing replay payload")["run_id"].as_s.should eq("run:wf-rp:evt-1:replay:2")
      replay_wait_for { store.task_status?("run:wf-rp:evt-1:replay:2") == "done" }.should be_true
      adapter.send_count.should eq(1)

      kinds = ledger.replay("run:wf-rp:evt-1").map(&.kind)
      kinds.should contain("run.replay_requested")
      started = ledger.replay("run:wf-rp:evt-1:replay:1").map(&.kind)
      started.should contain("run.replay_started")
      store.close
    end

    it "lists terminal/all runs with updated_at and rejects invalid state" do
      store = replay_tmp_store
      adapter = ReplayCountingAdapter.new
      engine = replay_engine(store, adapter)
      wf = replay_workflow("wf-ls", replay_send_action("notify", "notify:${trigger.event_id}"))
      engine.register(wf)
      engine.run_sync(wf, "evt-ls")
      view = ::Sebas::Orchestration::RunsView.new(store, ::Sebas::Orchestration::Ledger.new(store))

      terminal = view.list("terminal")
      terminal.size.should eq(1)
      row = JSON.parse(terminal.first.to_json)
      row["run_id"].as_s.should eq("run:wf-ls:evt-ls")
      row["status"].as_s.should eq("done")
      row["updated_at"].as_s.should_not be_empty
      view.list("all").size.should eq(1)
      # unfinished 仍是 intent 口径（run_sync 不结 intent → dispatched 可见），
      # 终态判定以 task 状态为准（terminal 段已断言 done）。
      unfinished = JSON.parse(view.list("unfinished").first.to_json)
      unfinished["run_id"].as_s.should eq("run:wf-ls:evt-ls")
      unfinished["status"].as_s.should eq("dispatched")

      expect_raises(ArgumentError) { view.list("bogus") }
      ::Sebas::Orchestration::RunsView.valid_state?("terminal").should be_true
      store.close
    end
  end
end
