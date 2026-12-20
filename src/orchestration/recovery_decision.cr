require "./run_recovery"
require "../tools/registry"

# 恢复裁决纯函数（M10-WP2 #830，unattended-recovery.md §6–§7）。
#
# 职责：把 WP1 结构化错误、动作 replay 标注、幂等键、checkpoint、Attempt 次数、
# elapsed、共享 deadline 与 retry_after 裁决为闭集动作，并给出 retry_later 的
# 退避时长。无 IO、无时钟、无随机——所有时间与抖动由调用方注入，同样输入
# 必得同样输出（§6「恢复策略是纯函数」）。副作用（建恢复记录、派发 Attempt）
# 集中在恢复服务（WP3 接线），本模块不写任何状态。
#
# 判定顺序逐条对应 §6 编号，次序即契约（矩阵 spec 逐条钉死）：
# 1. outcome_unknown：有可靠 reconcile 则 reconcile，否则 wait_user；不得 retry_later。
# 2. needs_user：wait_user，不消耗自动 Attempt（WP3 预算口径依赖此条）。
# 3. permanent：fail，不做无意义重试。
# 4. transient：仅 replay: safe（Q7 安全集合）进入退避计算；未标注/effectful fail-closed。
# 5. 预算（次数/elapsed/deadline）耗尽：needs_attention，Run 保持 failed（Q5=A）。
# 6. 未分类错误（category nil）：fail——未知工具/错误不得自动恢复。
module Sebas
  module Orchestration
    module RecoveryDecision
      # 裁决输出闭集（§6）；json_name 与持久化/日志/task.end 同名。
      enum Verdict
        RetryLater
        WaitUser
        Reconcile
        NeedsAttention
        Fail

        def json_name : String
          case self
          in .retry_later?     then "retry_later"
          in .wait_user?       then "wait_user"
          in .reconcile?       then "reconcile"
          in .needs_attention? then "needs_attention"
          in .fail?            then "fail"
          end
        end
      end

      # Action 层默认预算（§7）：总 Attempt 3 次含原 Run；30s 起始退避、15m
      # 封顶、指数增长加抖动；max elapsed 2h。合法 retry_after 可延后唤醒，
      # 但最终 deadline 优先——越线即预算耗尽。
      MAX_ATTEMPTS  =  3
      BACKOFF_START = 30
      BACKOFF_CAP   = 15 * 60
      MAX_ELAPSED   = 2 * 3600

      # 恢复状态闭集（§5 恢复 occurrence 状态，落 occurrences.state 扩展；
      # 'claimed' 是既有 lease 态不算持久恢复态，见 run_recovery_store）。
      RECOVERY_STATES = %w[retry_wait waiting_user reconciling needs_attention]

      # 状态机（§5 进入/离开条件表）：闭集映射，未知 from/to 一律 false
      # （fail-closed）。'skipped'=用户跳过该动作恢复；'superseded'=用户取消。
      # retry_wait→claimed 由原子 claim 完成；claimed→持久态由派发结果决定（WP3）。
      TRANSITIONS = {
        "retry_wait"      => %w[claimed skipped superseded],
        "claimed"         => RECOVERY_STATES,
        "waiting_user"    => %w[retry_wait skipped superseded],
        "reconciling"     => %w[retry_wait waiting_user needs_attention skipped superseded],
        "needs_attention" => %w[retry_wait skipped superseded],
      }

      def self.valid_transition?(from : String, to : String) : Bool
        TRANSITIONS[from]?.try(&.includes?(to)) || false
      end

      # 裁决输入：字段全部来自持久事实（WP1 ToolResult 错误面、DSL replay 标注、
      # 幂等键存在性、checkpoint 引用、Attempt 谱系计数、失败时刻与 deadline）。
      # checkpoint 当前不参与 §6 分支——随记录持久化供对账/续跑消费（WP3+）；
      # jitter ∈ [0,1) 由调用方注入（随机不进纯函数）。
      # max_attempts（M10-WP3 #831）：workflow 级有限预算覆盖（§7「workflow 可
      # 声明有限预算」），缺省 MAX_ATTEMPTS 保持 WP2 口径。
      record Input,
        code : String?, category : ::Sebas::Tools::ErrorCategory?,
        replay : String, idempotent : Bool, checkpoint : String?,
        attempts : Int32, elapsed : Time::Span, deadline : Time?,
        retry_after : Int32?, reconcile_capable : Bool, now : Time,
        jitter : Float64 = 0.0, max_attempts : Int32 = MAX_ATTEMPTS

      # 裁决输出：verdict 闭集；delay 仅 retry_later 携带（秒，含抖动与
      # retry_after 延后，未越 deadline），其余为 nil。
      record Decision, verdict : Verdict, delay : Int32? do
        def retry_later? : Bool
          verdict.retry_later?
        end
      end

      # §6 判定：分支顺序即文档编号次序，禁止重排（预算让位于 outcome_unknown /
      # needs_user 是显式契约——等待用户与对账不消耗自动 Attempt 预算）。
      # §6.6 未分类（category nil）先行短路：规则 1–4 只作用于闭集成员，nil
      # 无资格进入任何恢复路径，判定结果与文档次序一致。
      def self.decide(input : Input) : Decision
        category = input.category
        return Decision.new(Verdict::Fail, nil) if category.nil?
        return transient_decision(input) if category.transient?

        case category
        when .outcome_unknown?
          # §6.1：不得直接 retry_later；无对账能力等待用户，不假装已对账（Q6）。
          return Decision.new(Verdict::Reconcile, nil) if input.reconcile_capable
          return Decision.new(Verdict::WaitUser, nil)
        when .needs_user?
          # §6.2：补凭据/补信息走等待用户，不烧 Attempt。
          return Decision.new(Verdict::WaitUser, nil)
        when .permanent?
          # §6.3：参数/权限/业务拒绝——保持失败。
          return Decision.new(Verdict::Fail, nil)
        end
        Decision.new(Verdict::Fail, nil)
      end

      # §6.4：Q7=C——replay: safe 默认 retry_later；WP5（#833，§11）扩「明确
      # 声明幂等的写动作」：effectful + 携带稳定键（idempotent）+ 错误可恢复 →
      # 开放自动重试；未标注与无键 effectful 仍 fail-closed（未标注从严，
      # design.md §7.3 同口径）。§6.5 预算约束与 deadline 越线同 safe 口径。
      # （独立方法守 decide 圈复杂度；WP5 注释口径与注释块一并迁移。）
      private def self.transient_decision(input : Input) : Decision
        return Decision.new(Verdict::Fail, nil) unless RunRecovery.replayable?(input.replay) ||
                                                       (input.replay == "effectful" && input.idempotent)
        return Decision.new(Verdict::NeedsAttention, nil) if budget_exhausted?(input)

        delay = backoff_seconds(input.attempts, input.jitter, input.retry_after)
        if deadline = input.deadline
          return Decision.new(Verdict::NeedsAttention, nil) if input.now + delay.seconds > deadline
        end
        Decision.new(Verdict::RetryLater, delay)
      end

      # 次数/elapsed/deadline 任一耗尽即 true（§6.5）。attempts 含原 Run；
      # 上限取 input.max_attempts（workflow 级覆盖，缺省 MAX_ATTEMPTS）；
      # deadline 已过即耗尽（不得再安排新等待，§7）。
      def self.budget_exhausted?(input : Input) : Bool
        return true if input.attempts >= input.max_attempts
        return true if input.elapsed.total_seconds >= MAX_ELAPSED
        if deadline = input.deadline
          return true if deadline <= input.now
        end
        false
      end

      # 退避（§7）：30s 起始按已执行次数指数增长、15m 封顶、jitter 只增不减
      # （范围 [0,1) 乘 base 取整）；合法 retry_after 可延后本次唤醒——越线
      # 与否由 decide 的 deadline 检查裁决，这里只取较大者。
      def self.backoff_seconds(attempts : Int32, jitter : Float64 = 0.0,
                               retry_after : Int32? = nil) : Int32
        base = BACKOFF_START
        [(attempts - 1), 0].max.times do
          base *= 2
          break if base >= BACKOFF_CAP
        end
        base = BACKOFF_CAP if base > BACKOFF_CAP
        delay = base + (base * jitter.clamp(0.0, 1.0)).to_i
        delay = BACKOFF_CAP if delay > BACKOFF_CAP
        return retry_after if retry_after && retry_after > delay
        delay
      end
    end
  end
end
