require "spec"
require "../../src/orchestration/recovery_decision"

# 恢复裁决矩阵 spec（M10-WP2 #830）：§6 判定顺序逐条钉死 + §7 预算边界 +
# 状态机闭集。纯函数——时间/抖动全部显式注入，同样输入必得同样输出。
module RecoveryDecisionSpec
  # 全参具名默认（类型显式，nilable 字段可覆盖为 nil）。
  def self.input(code : String? = "tool_timeout",
                 category : ::Sebas::Tools::ErrorCategory? = ::Sebas::Tools::ErrorCategory::Transient,
                 replay : String = "safe",
                 idempotent : Bool = true,
                 checkpoint : String? = nil,
                 attempts : Int32 = 1,
                 elapsed : ::Time::Span = ::Time::Span.new(seconds: 0),
                 deadline : ::Time? = nil,
                 retry_after : Int32? = nil,
                 reconcile_capable : Bool = false,
                 now : ::Time = ::Time.utc(2026, 12, 19, 12, 0, 0),
                 jitter : Float64 = 0.0,
                 max_attempts : Int32 = ::Sebas::Orchestration::RecoveryDecision::MAX_ATTEMPTS) : ::Sebas::Orchestration::RecoveryDecision::Input
    ::Sebas::Orchestration::RecoveryDecision::Input.new(
      code: code, category: category, replay: replay, idempotent: idempotent,
      checkpoint: checkpoint, attempts: attempts, elapsed: elapsed,
      deadline: deadline, retry_after: retry_after,
      reconcile_capable: reconcile_capable, now: now, jitter: jitter,
      max_attempts: max_attempts)
  end

  def self.decide(**overrides)
    ::Sebas::Orchestration::RecoveryDecision.decide(input(**overrides))
  end

  D = ::Sebas::Orchestration::RecoveryDecision
  T = ::Sebas::Tools::ErrorCategory
end

describe "恢复裁决矩阵（M10-WP2 §6）" do
  it "Q7=C：transient + replay: safe 得 retry_later（起始退避 30s）" do
    d = RecoveryDecisionSpec.decide
    d.verdict.retry_later?.should be_true
    d.delay.should eq(30)
  end

  it "Q7=C：未标注 replay 的 transient fail-closed，不得自动恢复" do
    RecoveryDecisionSpec.decide(replay: "").verdict.fail?.should be_true
  end

  it "Q7=C：replay: effectful 且无稳定键不自动恢复（§11 收紧面不变）" do
    RecoveryDecisionSpec.decide(replay: "effectful", idempotent: false).verdict.fail?.should be_true
  end

  it "§11：effectful + 稳定键 + transient 开放自动重试（WP5 #833）" do
    RecoveryDecisionSpec.decide(replay: "effectful", idempotent: true).verdict.retry_later?.should be_true
  end

  it "Q7=C：未分类错误（category nil）不得自动恢复——未知工具 fail-closed" do
    RecoveryDecisionSpec.decide(category: nil, code: "some_code").verdict.fail?.should be_true
  end

  it "§6.1：outcome_unknown 有 reconcile 能力 → reconcile，永不直接 retry_later" do
    d = RecoveryDecisionSpec.decide(category: ::Sebas::Tools::ErrorCategory::OutcomeUnknown, reconcile_capable: true)
    d.verdict.reconcile?.should be_true
  end

  it "§6.1/Q6：outcome_unknown 无对账能力 → wait_user，不假装已对账" do
    RecoveryDecisionSpec.decide(category: ::Sebas::Tools::ErrorCategory::OutcomeUnknown).verdict.wait_user?.should be_true
  end

  it "§6.2：needs_user → wait_user（预算耗尽也不改道——等待用户不消耗 Attempt）" do
    d = RecoveryDecisionSpec.decide(category: ::Sebas::Tools::ErrorCategory::NeedsUser, attempts: 3)
    d.verdict.wait_user?.should be_true
  end

  it "§6.3：permanent → fail，不做无意义重试" do
    RecoveryDecisionSpec.decide(category: ::Sebas::Tools::ErrorCategory::Permanent, replay: "safe").verdict.fail?.should be_true
  end

  it "Q5=A：次数预算耗尽（3 次含原 Run）→ needs_attention" do
    RecoveryDecisionSpec.decide(attempts: 3).verdict.needs_attention?.should be_true
  end

  it "Q5=A：2h max elapsed 耗尽 → needs_attention" do
    RecoveryDecisionSpec.decide(elapsed: ::Time::Span.new(seconds: ::Sebas::Orchestration::RecoveryDecision::MAX_ELAPSED))
      .verdict.needs_attention?.should be_true
  end

  it "§7：deadline 已过即预算耗尽，不得再安排新等待" do
    d = RecoveryDecisionSpec.decide(deadline: ::Time.utc(2026, 12, 19, 11, 59, 0))
    d.verdict.needs_attention?.should be_true
  end

  it "§7：退避越过共享 deadline → 最终 deadline 优先，转 needs_attention" do
    deadline = ::Time.utc(2026, 12, 19, 12, 0, 10) # now+10s < 30s 退避
    RecoveryDecisionSpec.decide(deadline: deadline).verdict.needs_attention?.should be_true
  end

  it "§7：retry_after 延后唤醒但不越 deadline——deadline 内取 retry_after" do
    deadline = ::Time.utc(2026, 12, 19, 12, 10, 0)
    d = RecoveryDecisionSpec.decide(retry_after: 120, deadline: deadline)
    d.verdict.retry_later?.should be_true
    d.delay.should eq(120)
  end

  it "§7：retry_after 越过 deadline → needs_attention" do
    deadline = ::Time.utc(2026, 12, 19, 12, 1, 0) # now+60s < retry_after 120s
    RecoveryDecisionSpec.decide(retry_after: 120, deadline: deadline)
      .verdict.needs_attention?.should be_true
  end

  it "§7：退避指数增长（第 2 次失败 60s），jitter 只增不减且确定性" do
    RecoveryDecisionSpec.decide(attempts: 2).delay.should eq(60)
    RecoveryDecisionSpec.decide(attempts: 2, jitter: 0.5).delay.should eq(90)
    # 同样输入必得同样输出（纯函数契约）
    RecoveryDecisionSpec.decide(attempts: 2, jitter: 0.5).delay.should eq(90)
  end

  it "§7：退避封顶 15m；retry_after 超过封顶可延后（预算内）" do
    # 封顶是退避曲线本身的性质——attempts=8 已耗尽次数预算（needs_attention），
    # 走不到退避路径，故直接测 backoff_seconds；retry_after 路径用预算内的 2 次。
    ::Sebas::Orchestration::RecoveryDecision.backoff_seconds(8).should eq(
      ::Sebas::Orchestration::RecoveryDecision::BACKOFF_CAP)
    d = RecoveryDecisionSpec.decide(attempts: 2, retry_after: 3600)
    d.verdict.retry_later?.should be_true
    d.delay.should eq(3600)
  end

  it "attempts 输入 0（未执行）按起始退避处理，不崩溃" do
    RecoveryDecisionSpec.decide(attempts: 0).delay.should eq(30)
  end

  it "budget_exhausted? 边界：恰好 3 次耗尽、elapsed 越线、deadline 相等" do
    i3 = RecoveryDecisionSpec.input(attempts: 3)
    ::Sebas::Orchestration::RecoveryDecision.budget_exhausted?(i3).should be_true
    i2 = RecoveryDecisionSpec.input(attempts: 2, elapsed: ::Time::Span.new(seconds: ::Sebas::Orchestration::RecoveryDecision::MAX_ELAPSED - 1))
    ::Sebas::Orchestration::RecoveryDecision.budget_exhausted?(i2).should be_false
    i_eq = RecoveryDecisionSpec.input(deadline: ::Time.utc(2026, 12, 19, 12, 0, 0))
    ::Sebas::Orchestration::RecoveryDecision.budget_exhausted?(i_eq).should be_true
  end
end

describe "恢复状态机闭集（M10-WP2 §5）" do
  it "retry_wait：可 claim、可用户跳过/取消" do
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("retry_wait", "claimed").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("retry_wait", "skipped").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("retry_wait", "superseded").should be_true
  end

  it "claimed：派发落回四个持久恢复态" do
    %w[retry_wait waiting_user reconciling needs_attention].each do |target|
      ::Sebas::Orchestration::RecoveryDecision.valid_transition?("claimed", target).should be_true
    end
  end

  it "waiting_user：条件满足显式 resume 回 retry_wait，或取消" do
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("waiting_user", "retry_wait").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("waiting_user", "superseded").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("waiting_user", "claimed").should be_false
  end

  it "reconciling：裁决完成四路（继续/等待用户/预算耗尽/取消）" do
    %w[retry_wait waiting_user needs_attention].each do |target|
      ::Sebas::Orchestration::RecoveryDecision.valid_transition?("reconciling", target).should be_true
    end
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("reconciling", "retry_later").should be_false
  end

  it "needs_attention：用户 retry / skip / cancel 三路" do
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("needs_attention", "retry_wait").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("needs_attention", "skipped").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("needs_attention", "superseded").should be_true
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("needs_attention", "claimed").should be_false
  end

  it "终态无出边；未知态 fail-closed" do
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("skipped", "retry_wait").should be_false
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("superseded", "claimed").should be_false
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("unknown_state", "retry_wait").should be_false
    ::Sebas::Orchestration::RecoveryDecision.valid_transition?("retry_wait", "unknown_state").should be_false
  end

  it "Verdict json_name 闭集与 §6 输出集一致" do
    names = ::Sebas::Orchestration::RecoveryDecision::Verdict.values.map(&.json_name)
    names.sort.should eq(%w[fail needs_attention reconcile retry_later wait_user].sort)
  end
end

describe "workflow 级预算覆盖（M10-WP3 §7）" do
  it "max_attempts=2：谱系 2 次即耗尽（默认仍为 3）" do
    RecoveryDecisionSpec.decide(attempts: 2, max_attempts: 2).verdict.needs_attention?.should be_true
    RecoveryDecisionSpec.decide(attempts: 1, max_attempts: 2).verdict.retry_later?.should be_true
  end

  it "缺省 max_attempts：Input 默认值 = MAX_ATTEMPTS(3)，WP2 口径不变" do
    input = RecoveryDecisionSpec.input(attempts: 2)
    ::Sebas::Orchestration::RecoveryDecision.budget_exhausted?(input).should be_false
    RecoveryDecisionSpec.decide(attempts: 2).verdict.retry_later?.should be_true
  end
end
