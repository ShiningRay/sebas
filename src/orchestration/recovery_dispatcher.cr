require "json"
require "./engine"
require "./recovery_decision"
require "./recovery_notifier"
require "./report_delivery"
require "./replan"
require "../providers/providers"
require "./run_recovery"
require "./run_id"
require "../platform/store/store"
require "../log"

# 持久恢复派发器（M10-WP3 #831，unattended-recovery.md §6–§8）：把 WP2 裁决
# 纯函数与持久恢复记录接成自动恢复闭环。
#
# 两条入口：
# - `on_action_failed`：Engine 失败路径挂钩（§8「Engine 先保存原失败 Run、memo
#   与账本，再建立恢复记录」——调用时失败审计已全部落定）。裁决为 retry_later /
#   wait_user / needs_attention 才落记录；fail 与未分类不落（行为与未接恢复时
#   完全一致）。既有活动记录（同 (原 Run, 失败 action) 身份）只刷新 payload，
#   不重复创建（§5「同一组合至多一条活动恢复记录」）。
# - `dispatch_due`：到期扫描（生产挂在 TriggerManager cron 循环）。原子 claim
#   恰一执行者 → 回读 Attempt 谱系对账（§8「确定性 id 和回读对账」）→ 按
#   谱系状态分流：在途即 watch 轮询；done 即收口；failed 即重新裁决续期；
#   interrupted / 用户中止 / 证据不足 fail-closed 转 waiting_user /
#   needs_attention。
#
# Attempt 创建复用 replay 基座（§8「新 Attempt 复用 replay run id、replay_of、
# 原 trigger scope 与 tasks.parent_id」）：run id `<orig>:replay:<n>` 确定性
# 派生，创建前逐号回读跳过「有意向无任务」的孤儿（创建中途崩溃窗口）；
# 幂等键展开沿用原 trigger event id（Engine.trigger_scope_for），副作用作用域
# 与原 Run 相同。派发前置复核（§8「自动 Attempt 必须满足现有 replay 前置」）：
# effectful 动作缺稳定幂等键、fork/join 编排原语（fork_id 随机，重放必双投）、
# 原 Run 非 failed 终态——任一成立不自动重放，转 needs_attention 交用户。
#
# 手工 replay 互斥（§8「同一恢复记录只有一个执行者」）：RunReplayWriter 经
# claim_run_recovery_manual 认领同一记录；本派发器在途/持有期间手工 409。
class Sebas::Orchestration::RecoveryDispatcher
  Log = Sebas::Log.for("orchestration.recovery")

  # claim 租约：只覆盖「读谱系 + 裁决 + 派发 + 收口」这一段（Attempt 执行期
  # 不持锁——记录回 retry_wait 短周期 watch，崩溃由租约过期回收重扫）。
  CLAIM_TTL = 60.seconds
  # watch 轮询间隔：Attempt 在途时记录的下次检查时间（非退避——只查谱系状态）。
  WATCH_INTERVAL = 30.seconds

  getter store : ::Sebas::Platform::Store::Store

  # 通知器（M10-WP4 #832）：waiting_user / reconcile_unavailable /
  # budget_exhausted / deadline_risk 四类迁移通知，同因去重；nil = 未装配
  # （仅无通知，既有调用方行为不变）。
  getter notifier : RecoveryNotifier?

  # clock/jitter 注入（裁决纯函数同口径：随机与时钟不进逻辑，spec 注入定值）。
  # registry（M10-WP5 #833）：工具对账能力查找——outcome_unknown 错误时对
  # 具备 reconcile 能力的工具先对账再裁决；nil = 无注册表（全部按无能力）。
  def initialize(@store : ::Sebas::Platform::Store::Store, @engine : Engine,
                 @ledger : Ledger? = nil,
                 @clock : -> ::Time = -> { ::Time.utc },
                 @jitter : -> Float64 = -> { Random.rand },
                 @notifier : RecoveryNotifier? = nil,
                 @registry : ::Sebas::Tools::Registry? = nil,
                 @replan_provider : ::Sebas::Providers::Provider? = nil,
                 @reports : ReportDelivery? = nil)
    # 用户处置终态（skip / cancel）收口回执挂恢复写服务落库点（M11.4-WP3
    # #966）：store 回调不依赖 admin 写服务签名。回调异常不影响迁移结果。
    @store.on_run_recovery_terminated = ->(recovery_id : String, to_state : String) do
      on_user_terminated(recovery_id, to_state)
      nil
    end
  end

  # 当前时钟（WP4 写服务与派发器共用时间基，避免 watch due 与扫描
  # 跨时钟漂移）。
  def now : ::Time
    @clock.call
  end

  def worker_id : String
    "recovery:#{System.hostname}:#{Process.pid}"
  end

  # ---- 入口三：WP4 用户命令派发（resume/retry 共用，#832）----
  #
  # 前置：调用方（RecoveryWriteService）已完成状态校验/迁移与审计。此处
  # 原子认领 → 派发前置复核 → 创建 Attempt → 回 watch。用户权威绕过 decide
  # （needs_user 的记录 resume 后不再弹回 waiting_user——§9「从原记录继续」），
  # 派发前置复核（effectful 缺键/fork 原语）仍生效。返回状态符号供命令面
  # 映射 HTTP 语义：dispatched / in_flight(409) / blocked(409+原因) /
  # not_found(404) / workflow_unregistered(412) / conflict / error。
  def dispatch_user_command(recovery_id : String, operator : String,
                            now : ::Time) : Symbol
    row = @store.run_recovery(recovery_id)
    return :not_found unless row
    orig = row.payload.original_run_id
    workflow = workflow_for(orig)
    return :workflow_unregistered unless workflow
    worker = "user-cmd:#{System.hostname}:#{Process.pid}"
    return :in_flight unless @store.claim_run_recovery_manual(recovery_id, worker, CLAIM_TTL, now)
    if reason = dispatch_blocker(workflow, orig)
      settle_attention(recovery_id, worker, now, orig, "user_cmd_blocked:#{reason}")
      return :blocked
    end
    attempt_id = create_attempt(orig, workflow, now)
    unless attempt_id
      settle_watch(recovery_id, worker, now, orig, "attempt_create_conflict")
      return :conflict
    end
    ledger(orig, "recovery.user_dispatch",
      %({"operator": #{operator.to_json}, "attempt_run_id": #{attempt_id.to_json}}))
    settle_watch(recovery_id, worker, now, orig, "user_attempt_dispatched")
    :dispatched
  rescue ex
    Log.error(exception: ex) { "user dispatch failed: #{recovery_id}" }
    :error
  end

  # ---- 入口一：Engine 失败路径挂钩 ----

  def on_action_failed(workflow : DSL::Workflow, run_id : String,
                       action : DSL::Action, result : Tools::ToolResult) : Nil
    return unless recovery_enabled?(workflow)
    now = @clock.call
    orig = self.class.original_run_id(run_id)
    lineage = @store.attempt_runs(orig)
    payload = build_payload(workflow, orig, action, result, lineage.size, now)

    # 既有活动/claimed 记录 → 只刷新失败事实（不动 state/due_at/claim——
    # 调度权归 dispatch_due 的谱系对账）。
    if @store.refresh_run_recovery_payload(orig, action.id, payload)
      ledger(orig, "recovery.failure_refreshed",
        %({"action": #{action.id.to_json}, "attempts": #{lineage.size}, "code": #{payload.error_code.to_json}}))
      return
    end

    decision = RecoveryDecision.decide(decision_input(workflow, payload, lineage.size,
      elapsed_seconds: 0, now: now, tool_name: action.tool))
    ledger(orig, "recovery.decision",
      %({"action": #{action.id.to_json}, "verdict": "#{decision.verdict.json_name}", "delay": #{decision.delay}}))
    create_by_verdict(payload, decision, now, failed_wall: now.to_rfc3339)
    if decision.verdict.wait_user? && @replan_provider
      generate_replan_suggestion(workflow, orig, action, payload)
    end
  rescue ex
    # 恢复创建失败不改变失败路径语义（Engine 已吞异常记账，此处双保险留日志）
    Log.error(exception: ex) { "recovery record failed: run=#{run_id} action=#{action.id}" }
  end

  # ---- 入口二：到期扫描（生产挂 TriggerManager cron 循环）----

  # 返回本轮实际处置（claim 成功并收口/派发）的记录数。handled 提到 begin
  # 之前：begin 内引入的变量在 rescue 分支一律 nilable。
  def dispatch_due(limit : Int32 = 10) : Int32
    handled = 0
    begin
      now = @clock.call
      worker = worker_id
      @store.due_run_recoveries(now.to_rfc3339, limit).each do |row|
        orig = row.payload.original_run_id
        workflow = workflow_for(orig)
        # 跳过不认领（不轮转不烧租约）：workflow 已注销或显式禁用恢复的记录
        # 留待用户处置（WP4 命令面），不静默改状态。
        next if workflow.nil? || !recovery_enabled?(workflow)
        next unless @store.claim_run_recovery(row.id, worker, CLAIM_TTL, now)
        # reconciling 行（WP5）：认领后走对账流，而非谱系分流
        if row.state == "reconciling"
          if reconcile_flow(row, workflow, worker, now)
            handled += 1
          end
          next
        end
        if process(row, workflow, worker, now)
          handled += 1
        end
      end
      handled
    rescue ex
      Log.error(exception: ex) { "recovery dispatch pass failed" }
      handled
    end
  end

  # ---- 谱系对账与分流 ----

  private def process(row : ::Sebas::Platform::Store::RunRecoveryRow,
                      workflow : DSL::Workflow, worker : String, now : ::Time) : Bool
    orig = row.payload.original_run_id
    lineage = @store.attempt_runs(orig)

    # 在途（自动/手工 Attempt 执行中；进程崩溃后的 running 行由重启
    # resume_interrupted 收口）→ watch 轮询，不重复派发（§8 并发防护）。
    if lineage.any? { |attempt_row| !::Sebas::Platform::Store::TERMINAL_RUN_STATUSES.includes?(attempt_row.status) }
      return settle_watch(row.id, worker, now, orig, "attempt_in_flight")
    end

    latest = lineage.last?
    if latest.nil?
      return settle_attention(row.id, worker, now, orig, "lineage_missing")
    end

    case latest.status
    when "done"
      # 恢复目标达成：先发收口回执（M11.4-WP3 #966，按原 Run 谱系单报 done），
      # 再 complete_run_recovery；回执幂等由键与账本保证，投递失败不阻塞收口。
      emit_closure_report(workflow, latest.id, orig, "done")
      @ledger.try(&.append(orig, "recovery.resolved",
        %({"attempt_run_id": #{latest.id.to_json}, "attempts": #{lineage.size}})))
      Log.info { "recovery resolved: #{orig} via #{latest.id}" }
      @store.complete_run_recovery(row.id, worker)
    when "failed"
      if lineage.size > row.payload.attempts
        # 新失败但 Engine 刷新未落（结果落库前强杀窗口）——错误事实不可信，
        # fail-closed（§6.6 证据不足）交用户裁决。
        settle_attention(row.id, worker, now, orig, "unreconciled_failure")
      else
        # Engine 已刷新失败事实 → 重新裁决续期（退避/预算/终局）。
        decision = decide_from_row(row.payload, lineage.size, workflow, now)
        ledger(orig, "recovery.decision",
          %({"action": #{row.payload.action_id.to_json}, "verdict": "#{decision.verdict.json_name}", "delay": #{decision.delay}, "attempts": #{lineage.size}}))
        apply_decision(row, workflow, worker, decision, now, orig)
      end
    when "interrupted"
      # Run 级恢复层属主（重启 resume_interrupted）；结果未知且 M10 无对账
      # 能力 → waiting_user（§6.1：不得 retry_later）。
      settle_wait_user(row.id, worker, now, orig, "attempt_interrupted",
        notify_reason: "reconcile_unavailable")
    when "stopped", "cancelled"
      # 用户中止目标 Run → needs_attention（TRANSITIONS claimed→needs_attention；
      # skip/cancel 的用户终态命令归 WP4）。
      settle_attention(row.id, worker, now, orig, "attempt_user_aborted")
    else
      settle_attention(row.id, worker, now, orig, "attempt_status_#{latest.status}")
    end
  end

  # 裁决落地：dispatch 前复核 replay 前置（§8），失败不派发转 needs_attention。
  private def apply_decision(row : ::Sebas::Platform::Store::RunRecoveryRow,
                             workflow : DSL::Workflow, worker : String,
                             decision : RecoveryDecision::Decision, now : ::Time,
                             orig : String) : Bool
    case decision.verdict
    when .retry_later?
      if reason = dispatch_blocker(workflow, orig)
        return settle_attention(row.id, worker, now, orig, reason)
      end
      attempt_id = create_attempt(orig, workflow, now)
      if attempt_id.nil?
        # 确定性 id 全被占用（异常竞争）——watch 下轮对账，不盲目重试。
        return settle_watch(row.id, worker, now, orig, "attempt_create_conflict")
      end
      ledger(orig, "recovery.attempt_started",
        %({"attempt_run_id": #{attempt_id.to_json}, "due": #{decision.delay}}))
      settle_watch(row.id, worker, now, orig, "attempt_dispatched")
    when .wait_user?
      # §10 通知原因按错误分类分流：needs_user=补凭据/补信息（waiting_user）；
      # outcome_unknown=无法自动对账（reconcile_unavailable）
      settle_wait_user(row.id, worker, now, orig, "verdict_wait_user",
        notify_reason: wait_user_reason(row.payload))
    when .needs_attention?
      # §10：预算耗尽与 deadline 风险分列（decide 两者都折为 NeedsAttention）；
      # 四类迁移通知（WP4 #832 契约 §9.2）在此两类的进入迁移触发，同因去重
      # 归 RecoveryNotifier。
      reason = attention_reason(row, workflow, now, orig)
      settle_attention(row.id, worker, now, orig, reason, notify_reason: reason)
    when .reconcile?
      # WP5（#833）：工具具备对账能力 → reconciling 态（due=now），下轮到期
      # 扫描走 reconcile_flow；本轮已持 claim，直接对账亦可——统一走流保证
      # 单执行者语义。
      reconcile_flow(row, workflow, worker, now)
    else # .fail?
      # §6.3 保持失败不重试；记录转 needs_attention 让用户可见可处置
      # （fail 不清记录——原 Run 审计与恢复记录都在，静默消失不可审计）。
      settle_attention(row.id, worker, now, orig, "verdict_fail")
    end
  end

  # ---- Attempt 创建（确定性 id + 回读对账）----

  # WP5 对账流（#833，§11）：claimed/reconciling 行调用失败动作工具的
  # reconcile（可选能力），按三值收口：
  # - applied  → 账本记脱敏证据，派发新 Attempt 继续后续动作（已生效副作用
  #              靠逐字稳定幂等键去重，不双发）
  # - not_applied → 仅当原重试条件满足（re-decide 得 retry_later）时重试
  # - unknown  → waiting_user（§11「等待用户，不自动重放」）
  # 先 settle claimed→reconciling 留审计痕，单执行者 claim 已持有。
  private def reconcile_flow(row : ::Sebas::Platform::Store::RunRecoveryRow,
                             workflow : DSL::Workflow, worker : String, now : ::Time) : Bool
    orig = row.payload.original_run_id
    begin
      action = workflow.actions.find(&.id.==(row.payload.action_id))
      return settle_attention(row.id, worker, now, orig, "reconcile_action_missing") unless action

      @store.settle_run_recovery(row.id, worker, "reconciling", now.to_rfc3339)
      verdict = call_reconcile(action, orig)

      case verdict.try(&.outcome)
      when :applied
        evidence = verdict.try(&.evidence) || ""
        ledger(orig, "recovery.reconciled",
          %({"outcome": "applied", "evidence": #{evidence.to_json}}))
        attempt_id = create_attempt(orig, workflow, now)
        unless attempt_id
          settle_watch(row.id, worker, now, orig, "attempt_create_conflict")
          return true
        end
        ledger(orig, "recovery.attempt_started",
          %({"attempt_run_id": #{attempt_id.to_json}, "after": "reconcile_applied"}))
        settle_watch(row.id, worker, now, orig, "reconciled_applied")
        Log.info { "reconcile applied: #{orig}/#{row.payload.action_id} → attempt #{attempt_id}" }
        true
      when :not_applied
        # 原重试条件满足才重试（§11）：not_applied 证明重试安全（效应未发生），
        # 按可恢复类重新裁决（预算/退避仍约束）；原错误类别不可恢复（permanent
        # 等）则不重试，转 needs_attention。满足时直接派发 Attempt 重试该动作
        # （不回对账循环——下轮 outcome_unknown 会再次对账成死循环）。
        decision = decide_from_row(row.payload, @store.attempt_runs(orig).size, workflow, now,
          category_override: ::Sebas::Tools::ErrorCategory::Transient)
        unless decision.verdict.retry_later?
          settle_attention(row.id, worker, now, orig, "reconciled_not_applied_no_retry")
          return true
        end
        if reason = dispatch_blocker(workflow, orig)
          settle_attention(row.id, worker, now, orig, reason)
          return true
        end
        attempt_id = create_attempt(orig, workflow, now)
        unless attempt_id
          settle_watch(row.id, worker, now, orig, "attempt_create_conflict")
          return true
        end
        ledger(orig, "recovery.reconciled",
          %({"outcome": "not_applied", "attempt_run_id": #{attempt_id.to_json}}))
        settle_watch(row.id, worker, now, orig, "reconciled_not_applied_retry")
        true
      else # :unknown 或工具未实现（nil）
        settle_wait_user(row.id, worker, now, orig, "reconcile_unknown",
          notify_reason: "reconcile_unavailable")
        true
      end
    rescue ex
      Log.error(exception: ex) { "reconcile flow failed: #{orig}" }
      settle_attention(row.id, worker, now, orig, "reconcile_error")
      true
    end
  end

  # 调用失败动作工具的 reconcile；无注册表/工具/能力 → nil（unknown 路径）。
  private def call_reconcile(action : DSL::Action, orig : String) : ::Sebas::Tools::ReconcileVerdict?
    registry = @registry
    return unless registry
    tool = registry.find(action.tool)
    return unless tool && tool.reconcile_capable?
    ctx = ::Sebas::Tools::ToolContext.new(original_session(orig), "engine",
      Engine.trigger_scope_for(orig), @store)
    # 幂等键逐字稳定：对账所见键 = 执行时展开键（${trigger.event_id} 同源展开）
    args = ::JSON.parse(action.args)
    pattern = "$" + "{trigger.event_id}" # 字面量模板，避免 Crystal 插值
    key = action.idempotency_key.gsub(pattern, Engine.trigger_scope_for(orig))
    unless key.empty?
      if hash = args.as_h?
        hash["idempotency_key"] = ::JSON::Any.new(key) unless hash.has_key?("idempotency_key")
        args = ::JSON::Any.new(hash)
      end
    end
    verdict = tool.reconcile(args, ctx)
    verdict
  rescue ex
    Log.warn(exception: ex) { "reconcile call failed for #{action.tool}（按 unknown 处理）" }
    ::Sebas::Tools::ReconcileVerdict.new(:unknown, "reconcile raised")
  end

  # reconciling → retry_wait（对账 not_applied 且重试条件满足时专用；
  # TRANSITIONS reconciling→retry_wait 合法，due 语义同 retry_wait）。
  private def settle_run_retry_wait(id : String, worker : String, due : String) : Bool
    @store.settle_run_recovery(id, worker, "retry_wait", due)
  end

  # 派发前置（§8「自动 Attempt 必须满足现有 replay 前置」）：任一命中返回
  # 原因串（转 needs_attention），全过返回 nil。
  private def dispatch_blocker(workflow : DSL::Workflow, orig : String) : String?
    status = @store.task_status?(orig)
    return "original_run_#{status || "missing"}" unless status == "failed"
    # effectful 缺稳定幂等键（契约 §6.4 / RunReplayWriter 前置③同口径）
    missing = workflow.actions
      .select { |a| a.replay == "effectful" && a.idempotency_key.empty? }
      .map(&.id)
    return "missing_idempotency_keys:#{missing.join(",")}" unless missing.empty?
    # fork/join 编排原语：fork_id 随机派生（Fork::Executor），重放必新建分身
    # 任务——无稳定幂等键，不自动重放（§8「缺稳定键不自动整 Run 重放」）。
    primitives = workflow.actions.select { |a| {"fork", "join"}.includes?(a.tool) }.map(&.id)
    return "orchestration_primitives:#{primitives.join(",")}" unless primitives.empty?
    nil
  end

  # 创建并派发 Attempt；返回 run id（并发冲突/创建失败返回 nil，由 watch 对账）。
  private def create_attempt(orig : String, workflow : DSL::Workflow, now : ::Time) : String?
    new_id, attempt_no = @store.next_run_replay_id(orig)
    trigger_event_id = Engine.trigger_scope_for(orig)
    started = @engine.replay(workflow, new_id, orig, attempt_no, trigger_event_id,
      original_session(orig))
    Log.info { "recovery attempt dispatched: #{new_id} (attempt #{attempt_no})" } if started
    started
  end

  # 沿用原 run 冻结的 ctx_session（RunReplayWriter 同口径）。
  private def original_session(run_id : String) : String
    raw = @store.task_payload(run_id)
    return Engine::DEFAULT_CTX_SESSION if raw.nil?
    parsed = JSON.parse(raw)
    parsed["session"]?.try(&.as_s?) || Engine::DEFAULT_CTX_SESSION
  rescue
    Engine::DEFAULT_CTX_SESSION
  end

  # ---- 收口（guarded settle；TRANSITIONS claimed→目标态均合法）----

  # 用户处置终态（#832 skip / cancel → skipped / superseded）的收口回执
  # （M11.4-WP3 #966）：按谱系最近 Run 终态映射——stopped → stopped，其余 →
  # failed；失败事实取恢复记录 payload 的 action_id 与该失败 Run 的
  # tasks.result，不重新执行或推断。仍受 workflow.report.on 过滤。
  def on_user_terminated(recovery_id : String, to_state : String) : Nil
    unless ::Sebas::Platform::Store::RunRecoveryStoreMethods::RECOVERY_TERMINAL_STATES.includes?(to_state)
      return
    end
    row = @store.run_recovery(recovery_id)
    return unless row
    orig = row.payload.original_run_id
    workflow = workflow_for(orig)
    return unless workflow && workflow.report
    lineage = @store.attempt_runs(orig)
    latest = lineage.last?
    return unless latest

    status = latest.status == "stopped" ? "stopped" : "failed"
    failed_action = nil
    error = nil
    if status == "failed"
      failed_action = row.payload.action_id
      failed_run = if latest.status == "failed"
                     latest
                   else
                     lineage.reverse.find { |item| item.status == "failed" }
                   end
      error = failed_run.try { |item| @store.task_result(item.id) }
    end
    emit_closure_report(workflow, latest.id, orig, status, failed_action, error)
  rescue ex
    Log.error(exception: ex) { "user recovery closure report failed: #{recovery_id} (#{to_state})" }
  end

  # 收口回执投递：报告装配复用 Engine 的同一 executor / ledger（与引擎终态
  # 挂钩同通道解析、memo 与 hook 门面）；任何异常只记日志，不阻塞收口。
  private def emit_closure_report(workflow : DSL::Workflow, basis_run_id : String,
                                  orig : String, status : String,
                                  failed_action : String? = nil,
                                  error : String? = nil) : Nil
    return unless workflow.report
    reports = @reports
    if reports.nil?
      ledger = @ledger
      return unless ledger
      reports = ReportDelivery.new(@store, @engine.executor, ledger)
      @reports = reports
    end
    reports.on_recovery_closed(
      workflow, basis_run_id, original_session(basis_run_id), status, failed_action, error)
  rescue ex
    Log.error(exception: ex) { "recovery closure report failed: #{orig} (#{status})" }
  end

  private def settle_watch(id : String, worker : String, now : ::Time,
                           orig : String, reason : String) : Bool
    ledger(orig, "recovery.watch", %({"reason": #{reason.to_json}}))
    @store.settle_run_recovery(id, worker, "retry_wait", (now + WATCH_INTERVAL).to_rfc3339)
  end

  private def settle_wait_user(id : String, worker : String, now : ::Time,
                               orig : String, reason : String,
                               notify_reason : String? = nil) : Bool
    ledger(orig, "recovery.wait_user", %({"reason": #{reason.to_json}}))
    settled = @store.settle_run_recovery(id, worker, "waiting_user", nil, now.to_rfc3339)
    notify_transition(orig, id, notify_reason, now) if settled && notify_reason
    settled
  end

  private def settle_attention(id : String, worker : String, now : ::Time,
                               orig : String, reason : String,
                               notify_reason : String? = nil) : Bool
    ledger(orig, "recovery.needs_attention", %({"reason": #{reason.to_json}}))
    Log.warn { "recovery needs_attention: #{orig} (#{reason})" }
    settled = @store.settle_run_recovery(id, worker, "needs_attention", nil, now.to_rfc3339)
    notify_transition(orig, id, notify_reason, now) if settled && notify_reason
    settled
  end

  # §10 迁移通知（四类闭集；同因去重在 RecoveryNotifier 内）。失败只影响
  # 通知本身（notifier 内部已兜），不改变恢复记录与 Run 状态。
  private def notify_transition(orig : String, id : String, reason : String, now : ::Time) : Nil
    return unless RecoveryNotifier::REASONS.includes?(reason)
    @notifier.try(&.notify(orig, id, reason, reason, original_session(orig), now))
  end

  # §10 wait_user 原因分流：needs_user=waiting_user；outcome_unknown=无法自动对账
  private def wait_user_reason(payload : ::Sebas::Platform::Store::RunRecoveryPayload) : String
    payload.error_category == "needs_user" ? "waiting_user" : "reconcile_unavailable"
  end

  # §10 needs_attention 原因分流：decide 把预算耗尽与 deadline 越线都折为
  # NeedsAttention——此处按输入拆分（次数/elapsed 耗尽 = budget_exhausted，
  # 仅 deadline 越线 = deadline_risk）
  private def attention_reason(row : ::Sebas::Platform::Store::RunRecoveryRow,
                               workflow : DSL::Workflow, now : ::Time,
                               orig : String) : String
    payload = row.payload
    attempts = @store.attempt_runs(orig).size
    input = decision_input(workflow, payload, attempts,
      elapsed_seconds: (now - ::Time.parse_rfc3339(payload.failed_at)).total_seconds.to_i, now: now,
      tool_name: payload.tool)
    if input.attempts >= input.max_attempts || input.elapsed.total_seconds >= RecoveryDecision::MAX_ELAPSED
      "budget_exhausted"
    else
      "deadline_risk"
    end
  end

  # ---- 裁决输入 ----

  # on_action_failed 入口：按本次失败事实 + 谱系计数裁决。
  private def create_by_verdict(payload : ::Sebas::Platform::Store::RunRecoveryPayload,
                                decision : RecoveryDecision::Decision, now : ::Time,
                                failed_wall : String) : Nil
    case decision.verdict
    when .retry_later?
      delay = decision.delay
      return unless delay # retry_later 必带退避（纯函数契约，防御兜底）
      due = (now + delay.seconds).to_rfc3339
      @store.create_run_recovery(payload, due)
      ledger(payload.original_run_id, "recovery.created",
        %({"action": #{payload.action_id.to_json}, "state": "retry_wait", "due": #{due.to_json}}))
    when .wait_user?
      @store.create_run_recovery_stateful(payload, "waiting_user", nil, failed_wall)
      ledger(payload.original_run_id, "recovery.created",
        %({"action": #{payload.action_id.to_json}, "state": "waiting_user"}))
      # 进入 waiting_user（§10 通知类 1；needs_user→waiting_user，
      # outcome_unknown→reconcile_unavailable）
      rid, _ = @store.run_recovery_identity(payload.original_run_id, payload.action_id)
      notify_transition(payload.original_run_id, rid, wait_user_reason(payload), now)
    when .needs_attention?
      @store.create_run_recovery_stateful(payload, "needs_attention", nil, failed_wall)
      ledger(payload.original_run_id, "recovery.created",
        %({"action": #{payload.action_id.to_json}, "state": "needs_attention"}))
    when .reconcile?
      # WP5（#833）：工具具备对账能力 → reconciling 态落记录（due=now，
      # 下轮到期扫描走对账流），不再是 waiting_user 兜底。
      due = now.to_rfc3339
      @store.create_run_recovery_stateful(payload, "reconciling", due, failed_wall)
      ledger(payload.original_run_id, "recovery.created",
        %({"action": #{payload.action_id.to_json}, "state": "reconciling", "due": #{due.to_json}}))
    else # .fail? ——不落记录（原 Run 审计即终局，行为与未接恢复一致）
    end
  end

  private def build_payload(workflow : DSL::Workflow, orig : String, action : DSL::Action,
                            result : Tools::ToolResult, attempts : Int32, now : ::Time) : ::Sebas::Platform::Store::RunRecoveryPayload
    # 共享 deadline（M10-WP6 #834，§7）：失败时刻 + workflow 声明的
    # deadline_seconds；Provider/Action/Intent 各层预算共同服从该 deadline——
    # decide 的 deadline 越线检查随之生效，到期不再安排新等待或新 Attempt。
    deadline = ::Sebas::Orchestration::Replan.deadline_at(now,
      workflow.recovery.try(&.deadline_seconds))
    ::Sebas::Platform::Store::RunRecoveryPayload.new(
      original_run_id: orig, action_id: action.id, tool: action.tool,
      replay: action.replay, idempotent: !action.idempotency_key.empty?,
      checkpoint: nil, error_code: result.code || "action_failed",
      error_category: result.category.try(&.json_name), attempts: attempts,
      deadline_at: deadline.try(&.to_rfc3339), failed_at: now.to_rfc3339
    )
  end

  # watch 重裁决输入：错误事实取记录 payload（Engine 失败路径已刷新），
  # 计数取谱系现值（不信任陈旧 payload.attempts——刷新窗口可能滞后）。
  private def decide_from_row(payload : ::Sebas::Platform::Store::RunRecoveryPayload,
                              attempts : Int32, workflow : DSL::Workflow, now : ::Time,
                              category_override : ::Sebas::Tools::ErrorCategory? = nil) : RecoveryDecision::Decision
    elapsed = now - ::Time.parse_rfc3339(payload.failed_at)
    RecoveryDecision.decide(decision_input(workflow, payload, attempts,
      elapsed_seconds: elapsed.total_seconds.to_i, now: now, tool_name: payload.tool,
      category_override: category_override))
  end

  private def decision_input(workflow : DSL::Workflow,
                             payload : ::Sebas::Platform::Store::RunRecoveryPayload,
                             attempts : Int32, elapsed_seconds : Int32, now : ::Time,
                             tool_name : String? = nil,
                             category_override : ::Sebas::Tools::ErrorCategory? = nil) : RecoveryDecision::Input
    RecoveryDecision::Input.new(
      code: payload.error_code,
      category: category_override ||
                payload.error_category.try { |raw| ::Sebas::Tools::ErrorCategory.from_json_name(raw) },
      replay: payload.replay, idempotent: payload.idempotent?, checkpoint: payload.checkpoint,
      attempts: attempts, elapsed: elapsed_seconds.seconds,
      deadline: payload.deadline_at.try { |raw| ::Time.parse_rfc3339(raw) },
      retry_after: nil, reconcile_capable: reconcile_capable?(tool_name), now: now,
      jitter: @jitter.call.clamp(0.0, 1.0),
      max_attempts: workflow.recovery.try(&.max_attempts) || RecoveryDecision::MAX_ATTEMPTS
    )
  end

  # 工具对账能力（M10-WP5 #833）：registry 查找该工具；无注册表或工具未
  # 注册 → 无能力（Q6 fail-closed）。
  private def reconcile_capable?(tool_name : String?) : Bool
    return false if tool_name.nil? || tool_name.empty?
    registry = @registry
    return false unless registry
    registry.find(tool_name).try(&.reconcile_capable?) || false
  end

  # ---- 受控重计划（M10-WP6 #834，§12）----

  # waiting_user 时生成「解释+重计划建议」：provider 失败/输出非法均不卡
  # worker（rescue 归档后继续）；建议仅入账本供管理面确认，不静默执行。
  def generate_replan_suggestion(workflow : DSL::Workflow, orig : String,
                                 action : DSL::Action,
                                 payload : ::Sebas::Platform::Store::RunRecoveryPayload) : Nil
    provider = @replan_provider
    return unless provider
    tools_meta = workflow.actions.map { |a| {"name" => a.id, "replay" => a.replay} }
    max_attempts = workflow.recovery.try(&.max_attempts) || RecoveryDecision::MAX_ATTEMPTS
    input = ::Sebas::Orchestration::Replan::PromptInput.new(
      orig, action.id, payload.error_code, payload.error_code, payload.checkpoint,
      tools_meta, (max_attempts - payload.attempts), payload.deadline_at)
    completion = provider.complete([::Sebas::Providers::Message.new("user", ::Sebas::Orchestration::Replan.build_prompt(input))])
    return if completion.error
    suggestion = ::Sebas::Orchestration::Replan.parse(completion.text)
    return unless suggestion
    outcome_unknown_id = payload.error_category == "outcome_unknown" ? action.id : nil
    gate = ::Sebas::Orchestration::Replan.gate(suggestion,
      workflow.actions.map { |a| ::Sebas::Orchestration::Replan::ReplanWorkflowAction.new(a.id, a.replay) },
      outcome_unknown_id)
    ledger(orig, "recovery.replan",
      %({"gate": #{gate.verdict.to_s.downcase.to_json}, "reason": #{gate.reason.to_json}, "explanation": #{suggestion.explanation.to_json}, "actions": #{suggestion.actions.size}}))
    Log.info { "replan suggestion gated: #{gate.verdict} (#{orig})" }
  rescue ex
    # 脚本化 provider 失败不卡恢复 worker（§13）：账本留痕后按确定性路径继续
    Log.warn(exception: ex) { "replan generation failed（不卡恢复 worker）" }
  end

  # ---- 依赖 ----

  private def workflow_for(orig : String) : DSL::Workflow?
    workflow_id = orig.split(":")[1]? || ""
    workflow_id.empty? ? nil : @engine.workflows[workflow_id]?
  end

  private def recovery_enabled?(workflow : DSL::Workflow) : Bool
    workflow.recovery.try(&.enabled) != false
  end

  private def ledger(run_id : String, kind : String, payload : String) : Nil
    @ledger.try(&.append(run_id, kind, payload))
  end

  # 原 Run 锚定：Attempt run（`<orig>:replay:<n>`）上的失败同样回挂原 Run 身份
  # （§5「恢复身份按原 Run 与失败 action 确定性派生」；trigger_scope_for 同款
  # 后缀剥离，保留 workflow 前缀）。
  def self.original_run_id(run_id : String) : String
    RunId.original_for(run_id)
  end
end
