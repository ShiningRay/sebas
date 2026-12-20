require "spec"
require "file_utils"
require "json"
require "../../src/sebas"

# 恢复对账 spec（M10-WP5 #833，unattended-recovery.md §11）：applied /
# not_applied / unknown 三值路径、跨 Attempt 幂等键逐字稳定（外部只记一次
# 效应）、effectful+稳定键写动作开放自动重试、无能力工具 Q6 进 waiting_user。

# 外部效应台账（本地假服务）：按幂等键记录效应——同键重复调用不记新效应
# （exactly-once 语义的假服务面）。
class RrExternalService
  getter effects = Hash(String, Int32).new(0)
  @mutex = Mutex.new

  def apply(key : String, succeed : Bool = true) : Bool
    @mutex.synchronize do
      # 稳定键去重：同键效应只记一次（外部幂等服务契约面）
      return true if @effects[key] > 0
      @effects[key] += 1
      succeed
    end
  end

  def recorded_once?(key : String) : Bool
    @mutex.synchronize { @effects[key] == 1 }
  end

  def recorded?(key : String) : Bool
    @mutex.synchronize { @effects[key] > 0 }
  end
end

# 幂等写假工具：效果台账走外部假服务。run_mode 控制：
# - :ok      正常生效（外部记一次效应）
# - :lost    效应已生效但响应丢失 → outcome_unknown（对账应得 applied）
# - :no_eff  未生效即失败（outcome_unknown）→ 对账应得 not_applied
class RrIdemTool < ::Sebas::Tools::Tool
  @external : RrExternalService
  property run_mode : Symbol = :ok

  def initialize(@external : RrExternalService)
    super("rr-idem.write", "idempotent write probe", ::Sebas::Tools::ReplaySemantics::Effectful,
      ::Sebas::Tools::Risk::High, ::Sebas::Tools::SideEffect::NetWrite)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    key = args["idempotency_key"]?.try(&.as_s?) || "unkeyed"
    case run_mode
    when :lost
      @external.apply(key) # 效应已生效，响应丢失
      ::Sebas::Tools::ToolResult.interrupted("response lost after effect (key=#{key[0, 16]})")
    when :no_eff
      # 未生效即失败（outcome_unknown：结果未知，外部无效应）
      ::Sebas::Tools::ToolResult.interrupted("failed before effect (key=#{key[0, 16]})")
    when :unknown
      # 无回执路径：效应未知（外部未记效应），对账必落 unknown
      ::Sebas::Tools::ToolResult.interrupted("no receipt (key=#{key[0, 16]})")
    when :transient
      # transient 失败（未生效，可恢复类别）
      ::Sebas::Tools::ToolResult.fail("transient before effect (key=#{key[0, 16]})", "rr_transient",
        ::Sebas::Tools::ErrorCategory::Transient)
    else
      @external.apply(key)
      ::Sebas::Tools::ToolResult.success("written #{key[0, 16]}")
    end
  end

  # 对账参考（本地假服务有台账 → 三值可判；真实渠道无回执应 unknown，
  # 参考口径见 executor.cr message.send）
  def reconcile_capable? : Bool
    true
  end

  def reconcile(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ReconcileVerdict?
    key = args["idempotency_key"]?.try(&.as_s?) || "unkeyed"
    return ::Sebas::Tools::ReconcileVerdict.new(:unknown, "no receipt") if run_mode == :unknown
    if @external.recorded?(key)
      ::Sebas::Tools::ReconcileVerdict.new(:applied, "external ledger has 1 effect for key")
    else
      ::Sebas::Tools::ReconcileVerdict.new(:not_applied, "external ledger has no effect for key")
    end
  end
end

# 无对账能力对照工具
class RrPlainTool < ::Sebas::Tools::Tool
  def initialize
    super("rr-plain.write", "no reconcile probe", ::Sebas::Tools::ReplaySemantics::Effectful,
      ::Sebas::Tools::Risk::High, ::Sebas::Tools::SideEffect::NetWrite)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    ::Sebas::Tools::ToolResult.interrupted("lost response, no reconcile capability")
  end
end

RR_T0 = ::Time.utc(2026, 12, 20, 11, 0, 0)

def rr_tmp_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-rr-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def rr_workflow(id : String, tool : String, key : String) : ::Sebas::Orchestration::DSL::Workflow
  action = ::Sebas::Orchestration::DSL::Action.new("w", tool, "{}", "effectful", key, "", 300)
  ::Sebas::Orchestration::DSL::Workflow.new(id, "t", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"),
    [action], nil, nil, nil)
end

def rr_setup(store, wf, registry : ::Sebas::Tools::Registry) : {::Sebas::Orchestration::Engine, ::Sebas::Orchestration::RecoveryDispatcher, ::Sebas::Admin::Service::RecoveryWriteService, RwTimeBox}
  engine = ::Sebas::Orchestration::Engine.new(store,
    ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new),
    ledger: ::Sebas::Orchestration::Ledger.new(store))
  engine.register(wf)
  box = RwTimeBox.new(RR_T0)
  dispatcher = ::Sebas::Orchestration::RecoveryDispatcher.new(store, engine,
    ::Sebas::Orchestration::Ledger.new(store), clock: -> { box.now }, jitter: -> { 0.0 },
    registry: registry)
  engine.on_action_failed = ->(w : ::Sebas::Orchestration::DSL::Workflow, run_id : String, a : ::Sebas::Orchestration::DSL::Action, r : ::Sebas::Tools::ToolResult) do
    dispatcher.on_action_failed(w, run_id, a, r)
  end
  writer = ::Sebas::Admin::Service::RecoveryWriteService.new(store, engine, dispatcher,
    ::Sebas::Orchestration::Ledger.new(store))
  {engine, dispatcher, writer, box}
end

def rr_wait_terminal(store, run_id, seconds : Time::Span = 5.seconds) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if %w[done failed].includes?(store.task_status?(run_id).to_s)
    sleep 20.milliseconds
  end
  %w[done failed].includes?(store.task_status?(run_id).to_s)
end

def rr_wait_until(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 20.milliseconds
  end
  condition.call
end

module Sebas
  describe "recovery reconcile (M10-WP5 #833)" do
    it "响应丢失：对账 applied → 记录证据并派发 Attempt，外部假服务只记一次效应" do
      store = rr_tmp_store
      external = RrExternalService.new
      tool = RrIdemTool.new(external)
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      tool.run_mode = :lost
      wf = rr_workflow("wf-rr-applied", "rr-idem.write", "evt-1")
      engine, dispatcher, _writer, box = rr_setup(store, wf, registry)
      orig = "run:wf-rr-applied:evt-1"
      rid = rw_id(store, orig, "w")

      engine.run_sync(wf, "evt-1").ok?.should be_false # 效应已生效、响应丢失
      external.recorded_once?("evt-1").should be_true
      tool.run_mode = :ok # 瞬态清除（响应最终送达/条件恢复），Attempt 应成功
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("reconciling") # on_action_failed 直落对账态

      box.now = RR_T0 + 5.seconds
      dispatcher.dispatch_due.should eq(1) # 对账流：applied → Attempt 派发
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      store.task_status?("#{orig}:replay:1").should eq("done") # Attempt 重跑动作：同键外部去重
      external.effects["evt-1"].should eq(1)                   # 跨 Attempt 外部只记一次效应
      box.now = RR_T0 + 500.seconds                            # watch due 之后
      dispatcher.dispatch_due.should eq(1)                     # 谱系 done → 记录终局
      store.run_recovery(rid).should be_nil
      ledger_kinds = ::Sebas::Orchestration::Ledger.new(store).replay(orig).map(&.kind)
      ledger_kinds.should contain("recovery.reconciled")
      store.close
    end

    it "未生效失败：对账 not_applied → 原重试条件满足才重试该动作（不跳过）" do
      store = rr_tmp_store
      external = RrExternalService.new
      tool = RrIdemTool.new(external)
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      tool.run_mode = :no_eff
      wf = rr_workflow("wf-rr-notapp", "rr-idem.write", "evt-2")
      engine, dispatcher, _writer, box = rr_setup(store, wf, registry)
      orig = "run:wf-rr-notapp:evt-2"
      rid = rw_id(store, orig, "w")

      engine.run_sync(wf, "evt-2").ok?.should be_false # 未生效即失败
      external.recorded?("evt-2").should be_false
      store.run_recovery(rid).should_not be_nil

      box.now = RR_T0 + 5.seconds
      dispatcher.dispatch_due.should eq(1) # 对账 not_applied → 原条件满足（transient）→ retry
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("retry_wait")
      row.due_at.should_not be_nil

      # 重试该动作（新 Attempt 重跑，外部此时记一次效应），Attempt 成功收口
      tool.run_mode = :ok
      box.now = RR_T0 + 40.seconds
      dispatcher.dispatch_due.should eq(1)
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      store.task_status?("#{orig}:replay:1").should eq("done")
      external.recorded_once?("evt-2").should be_true
      store.close
    end

    it "unknown 不自动重放：进入 waiting_user（无回执路径）" do
      store = rr_tmp_store
      external = RrExternalService.new
      tool = RrIdemTool.new(external)
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      tool.run_mode = :unknown
      wf = rr_workflow("wf-rr-unk", "rr-idem.write", "evt-3")
      engine, dispatcher, _writer, box = rr_setup(store, wf, registry)
      orig = "run:wf-rr-unk:evt-3"
      rid = rw_id(store, orig, "w")

      engine.run_sync(wf, "evt-3").ok?.should be_false
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("reconciling") # 有能力工具 outcome_unknown → 先对账

      box.now = RR_T0 + 5.seconds
      dispatcher.dispatch_due.should eq(1)                           # 对账 unknown → waiting_user
      store.run_recovery(rid).try(&.state).should eq("waiting_user") # 不自动重放

      box.now = RR_T0 + 3600.seconds
      dispatcher.dispatch_due.should eq(0) # 无自动唤醒
      external.effects["evt-3"].should eq(0)
      store.close
    end

    it "无 reconcile 能力的工具按 Q6 进入 waiting_user（对照面）" do
      store = rr_tmp_store
      registry = ::Sebas::Tools::Registry.new
      registry.register(RrPlainTool.new)
      wf = rr_workflow("wf-rr-plain", "rr-plain.write", "evt-4")
      engine, dispatcher, _writer, box = rr_setup(store, wf, registry)
      orig = "run:wf-rr-plain:evt-4"
      rid = rw_id(store, orig, "w")

      engine.run_sync(wf, "evt-4").ok?.should be_false
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("waiting_user")
      box.now = RR_T0 + 3600.seconds
      dispatcher.dispatch_due.should eq(0)
      store.close
    end

    it "effectful + 稳定键 + transient：开放自动重试（键逐字稳定，外部只记一次）" do
      store = rr_tmp_store
      external = RrExternalService.new
      tool = RrIdemTool.new(external)
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      # 第一次调用 transient 失败（未生效），恢复重试后成功
      tool.run_mode = :transient
      wf = rr_workflow("wf-rr-idem", "rr-idem.write", "evt-5")
      engine, dispatcher, _writer, box = rr_setup(store, wf, registry)
      orig = "run:wf-rr-idem:evt-5"
      rid = rw_id(store, orig, "w")

      engine.run_sync(wf, "evt-5").ok?.should be_false
      # effectful + 键 + transient → retry_later（不再 fail-closed）
      row = store.run_recovery(rid).should_not be_nil
      row.state.should eq("retry_wait")

      tool.run_mode = :ok
      box.now = RR_T0 + 31.seconds
      dispatcher.dispatch_due.should eq(1)
      rw_wait_terminal(store, "#{orig}:replay:1").should be_true
      store.task_status?("#{orig}:replay:1").should eq("done")
      external.recorded_once?("evt-5").should be_true

      # 幂等键逐字稳定：Attempt 与原 Run 的动作幂等键同源（trigger scope 相同）
      box.now = RR_T0 + 500.seconds # watch due 之后
      dispatcher.dispatch_due.should eq(1)
      store.run_recovery(rid).should be_nil
      store.close
    end
  end
end
