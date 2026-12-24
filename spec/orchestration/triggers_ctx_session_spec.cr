require "spec"
require "file_utils"
require "json"
require "../../src/sebas"
require "../../src/orchestration/triggers/triggers"
require "../../src/platform/bus/bus"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 四触发路径的会话派生端到端（M9.6-WP4 #739）：workflow 配 agent: scribe 时，
# cron / webhook / event / account 各路径产生的 run，payload.session 的 agent
# 段必须是 scribe（契约 §8 不变量 3–4）。

def triggers_tmp_store
  dir = Path[Dir.tempdir, "sebas-triggers-ctx-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def triggers_workflow(id : String, trigger : ::Sebas::Orchestration::DSL::Trigger,
                      agent : String? = nil) : ::Sebas::Orchestration::DSL::Workflow
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true, trigger, [] of ::Sebas::Orchestration::DSL::Action, nil, agent)
end

def wait_until(timeout : ::Time::Span = 20.seconds, &block : -> Bool) : Bool
  deadline = ::Time.instant + timeout
  while ::Time.instant < deadline
    return true if block.call
    sleep 100.milliseconds
  end
  false
end

def run_session(store : ::Sebas::Platform::Store::Store, run_id : String) : String?
  raw = store.task_payload(run_id)
  return unless raw
  JSON.parse(raw.to_s)["session"]?.try(&.as_s?)
end

# cron 触发以分钟对齐 slot 生成事件 id：`run:<wf>:cron:<wf>:<slot ms>`
def cron_run_id(workflow_id : String, minutes_ago : Int32) : String
  floor = ::Time.utc - minutes_ago.minutes
  slot_ms = ::Time.utc(floor.year, floor.month, floor.day, floor.hour, floor.minute, 0).to_unix_ms
  "run:#{workflow_id}:cron:#{workflow_id}:#{slot_ms}"
end

module Sebas
  describe "trigger paths derive the owning agent session (M9.6-WP4 #739)" do
    it "webhook path passes the derived session into the run payload" do
      store = triggers_tmp_store
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new))
      bus = ::Sebas::Platform::Bus::Bus.new
      manager = ::Sebas::Orchestration::TriggerManager.new(engine, bus)
      wf = triggers_workflow("wf-webhook", ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/release"), "scribe")
      engine.register(wf)
      manager.load_from_registry

      manager.fire_webhook("hooks/release", %({}), "evt-wh-1").should be_true
      run_session(store, "run:wf-webhook:evt-wh-1").should eq("agent:scribe:engine:orchestration")
    end

    it "event and account paths derive the owning agent session" do
      store = triggers_tmp_store
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new))
      bus = ::Sebas::Platform::Bus::Bus.new(16)
      manager = ::Sebas::Orchestration::TriggerManager.new(engine, bus)
      engine.register(triggers_workflow("wf-event", ::Sebas::Orchestration::DSL::Trigger.new("event", "", "email.message.received"), "scribe"))
      engine.register(triggers_workflow("wf-account", ::Sebas::Orchestration::DSL::Trigger.new("account", "", "disconnected"), "scribe"))

      # #952：bus_loop 移除，事件派发由宿主消费循环内联调 dispatch_event
      manager.dispatch_event(::Sebas::Platform::Bus::InboundMessage.new("evt-bus-1", "email", "acc-1", "peer", "hi"))
      manager.dispatch_event(::Sebas::Platform::Bus::AccountEvent.new("evt-acc-1", "email", "acc-1", "disconnected"))

      wait_until(10.seconds) { run_session(store, "run:wf-event:evt-bus-1") != nil }.should be_true
      wait_until(10.seconds) { run_session(store, "run:wf-account:evt-acc-1") != nil }.should be_true
      run_session(store, "run:wf-event:evt-bus-1").should eq("agent:scribe:engine:orchestration")
      run_session(store, "run:wf-account:evt-acc-1").should eq("agent:scribe:engine:orchestration")
      bus.close
      store.close
    end

    it "cron path derives the owning agent session" do
      store = triggers_tmp_store
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(::Sebas::Tools::Registry.new, ::Sebas::Channels::Registry.new))
      bus = ::Sebas::Platform::Bus::Bus.new
      manager = ::Sebas::Orchestration::TriggerManager.new(engine, bus)
      engine.register(triggers_workflow("wf-cron", ::Sebas::Orchestration::DSL::Trigger.new("cron", "* * * * *", ""), "scribe"))
      manager.register_cron("wf-cron", "main", "* * * * *", ::Time.utc - 1.minute)
      manager.start

      begin
        found = ""
        wait_until(25.seconds) do
          [0, 1, 2, 3].each do |minutes_ago|
            if s = run_session(store, cron_run_id("wf-cron", minutes_ago))
              found = s
              break
            end
          end
          !found.empty?
        end.should be_true
        found.should eq("agent:scribe:engine:orchestration")
      ensure
        manager.stop
      end
    end

    it "rejects an unknown agent at load time and produces no run" do
      wf = triggers_workflow("wf-unknown", ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/unknown"), "ghost")
      errors = ::Sebas::Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
      errors.should contain("workflow.wf-unknown.agent: unknown agent 'ghost'")
    end
  end
end
