require "../platform/store/store"
require "../log"

# Checkpoint 评估器（M5.2-WP1，commitments-calendar-integration.md §5.3 链路尾
# 「保持休眠 / 更新计划 / 提醒 / 请求审批 / 行动」+ §3.3 提醒纪律）。
#
# 到点不等于打扰（§2 原则 2）：评估产出五选一 + 完成收口；卡面验收——
# ①无变化连续三轮零投递 ②有变化按升级规则各投一次 ③完成后再到点无提醒
# （迟到提醒为零）。升级四条件（卡面）：新事实 / 不可逆期限临近 / 计划失效 /
# 需用户决定。
#
# 首版边界（卡面风险条款）：「上下文差异」以显式字段快照比对为界——
# context_version 单调前进即新事实，不做语义 diff；条件观察值 condition 走
# 约定文法（met/failed/needs_user/plan_invalidated/ready_to_act），由调用方
# （M5.3 捕获面/外部变化处理）显式传入。
#
# 纯函数 evaluate：行与上次 checkpoint 由调用方注入，无 IO；副作用集中在
# Applier（幂等评估写 + 不变式 1 读侧 guard + 收口取消），逐条可独立测试。
module Sebas
  module Orchestration
    # 评估产出五选一 + 完成收口（§5.3）
    enum EvalAction
      Silent  # 保持休眠（无新信息静默）
      Replan  # 更新计划（计划失效 → 请求重排）
      Remind  # 提醒
      Approve # 请求审批（需用户决定：补全/确认完成）
      Act     # 行动（条件就绪、无需打扰用户）
      Close   # 完成收口（终态到点或完成条件满足：关闭未来 Checkpoint 与未投递 Reminder）
    end

    # 升级四条件（卡面）：Decision.escalation 携带来源，投递各投一次
    enum Escalation
      NewFact            # 上下文版本前进（新事实）
      DeadlineNear       # 不可逆期限临近（now ≥ due_at - prepare_window 或已过期）
      PlanInvalidated    # 计划失效
      UserDecisionNeeded # 需用户决定
    end

    module CommitmentEvaluator
      Log = ::Sebas::Log.for("orchestration.evaluator")

      # 评估输入（显式快照为界）
      record Input,
        commitment : ::Sebas::Platform::Store::CommitmentRow,
        reason : String,                                 # time_due / condition_check / external_change / manual
        context_version : Int64,                         # 本次显式快照版本（单调前进即新事实）
        condition : String?,                             # 观察值文法：met/failed/needs_user/plan_invalidated/ready_to_act
        last : ::Sebas::Platform::Store::CheckpointRow?, # 上次评估（同因同版本不重推的比对基准）
        now : Time,
        version_delivered : Bool = false # 本版本投递行已存在（Applier 查 delivery? 注入）

      # 评估产出：action 五选一 + 升级来源 + 理由（审计可读）
      record Decision, action : EvalAction, escalation : Escalation?, reason : String

      # 条件观察值文法（首版显式快照，不做语义 diff）
      CONDITIONS = ["met", "failed", "needs_user", "plan_invalidated", "ready_to_act"]

      # 纯函数评估。优先级：终态收口 > 暂候 > 完成确认 > 升级四条件 > 新事实 > 静默。
      # 「无变化」= 同因（reason）+ 同上下文版本 + 同计划版本（§3.3 同因同版本
      # 不重推）——验收①「无变化连续三轮零投递」由此保证。
      # 例外（#360 review ①）：期限跨入升级窗口且本版本尚未投递时不静默——
      # 「已经提醒过」（version_delivered）与「此前尚未进入提醒窗口」分开，
      # 窗外或已投才去重。
      def self.evaluate(input : Input) : Decision
        c = input.commitment
        # 终态到点：迟到提醒为零（验收③）——收口未决提醒，不再产出投递
        if {"completed", "cancelled"}.includes?(c.state)
          return Decision.new(EvalAction::Close, nil, "终态 #{c.state} 到点：关闭未来检查点与未投递提醒，不投递")
        end
        # 暂候：明示「已保存，暂不跟进」（§3.2 暂候体验；调度查询已过滤 paused，防御面再挡）
        return Decision.new(EvalAction::Silent, nil, "paused：暂候，不占执行列表") if c.paused
        # 无变化静默（验收①）：同因同版本同计划 → 不重推；但期限已进窗且本版本
        # 未投递时不在此短路（放行到 deadline_decision，跨窗提醒一次）
        if (l = input.last) && l.reason == input.reason &&
           l.context_version == input.context_version &&
           input.condition.nil? &&
           (input.version_delivered || !deadline_near?(c, input.now))
          return Decision.new(EvalAction::Silent, nil,
            "同因(#{input.reason})同上下文版本(#{input.context_version})同计划版本(#{c.plan_version})：不重推")
        end

        condition_decision(c, input) ||
          deadline_decision(c, input) ||
          new_fact_decision(input) ||
          Decision.new(EvalAction::Silent, nil, "无新信息：保持休眠")
      end

      # 完成确认与观察值直判：met 按转移矩阵可连性分流收口/确认；其余观察值
      # 按升级四条件映射五选一（§3.2 T16 同源纪律：不越矩阵伪造完成）。
      private def self.condition_decision(c : ::Sebas::Platform::Store::CommitmentRow,
                                          input : Input) : Decision?
        if input.condition == "met"
          if {"active", "at_risk", "overdue"}.includes?(c.state)
            return Decision.new(EvalAction::Close, nil, "完成条件满足且 #{c.state} 可直达 completed：收口")
          end
          return Decision.new(EvalAction::Approve, Escalation::UserDecisionNeeded,
            "完成条件满足但 #{c.state} 不可直达 completed：请求用户确认完成")
        end
        case input.condition
        when "needs_user"       then Decision.new(EvalAction::Approve, Escalation::UserDecisionNeeded, "需用户决定")
        when "plan_invalidated" then Decision.new(EvalAction::Replan, Escalation::PlanInvalidated, "计划失效：请求重排")
        when "ready_to_act"     then Decision.new(EvalAction::Act, nil, "条件就绪：行动（不打扰用户）")
        when "failed"           then Decision.new(EvalAction::Remind, Escalation::NewFact, "条件失败：新事实提醒")
        end
      end

      # 不可逆期限临近（升级②）：now ≥ due_at - prepare_window 或已过期
      private def self.deadline_decision(c : ::Sebas::Platform::Store::CommitmentRow,
                                         input : Input) : Decision?
        return unless deadline_near?(c, input.now)
        Decision.new(EvalAction::Remind, Escalation::DeadlineNear,
          "不可逆期限临近（due_at=#{c.due_at}，prepare_window=#{c.prepare_window}）")
      end

      # 新事实（升级①）：上下文版本单调前进
      private def self.new_fact_decision(input : Input) : Decision?
        last = input.last
        return unless last && input.context_version > last.context_version
        Decision.new(EvalAction::Remind, Escalation::NewFact,
          "上下文版本 #{last.context_version} → #{input.context_version}：新事实")
      end

      # 期限临近判定：prepare_window 首版为整数秒字符串（显式快照边界）；
      # 缺省 threshold = due_at；解析失败不升级（fail-safe 静默，不猜）。
      def self.deadline_near?(c : ::Sebas::Platform::Store::CommitmentRow, now : Time) : Bool
        due_raw = c.due_at
        return false if due_raw.nil?
        due = ::Time.parse_rfc3339(due_raw)
        threshold = if (pw = c.prepare_window) && (seconds = pw.to_i?) && seconds >= 0
                      due - seconds.seconds
                    else
                      due
                    end
        now >= threshold
      rescue
        false
      end

      # checkpoint id 确定性派生：同因同版本重复评估映射同一行（幂等写去重键）
      def self.checkpoint_id(commitment_id : String, reason : String, context_version : Int64) : String
        "chk:#{commitment_id}:#{reason}:v#{context_version}"
      end

      # ---- 副作用面：评估落库 + 投递 + 收口（幂等，逐条守卫）----

      class Applier
        getter store : ::Sebas::Platform::Store::Store

        def initialize(@store : ::Sebas::Platform::Store::Store)
        end

        # 评估落地：副作用先行、checkpoint 收尾（#360 review ②原子性口径）——
        # 先投递/收口再写评估行，中途崩溃时下轮重放按已落库副作用继续（投递行
        # 在 → 不重复投递；收口已终态 → 各步幂等跳过），成功重放保持幂等；
        # 反序会留下「notified 评估行 + 无投递」的假成功并抑制补投。
        # 返回本次评估是否产生新投递（验收①②的计数口径）。
        def apply(input : Input, decision : Decision) : Bool
          c = input.commitment
          produced = case decision.action
                     when .remind?
                       deliver_once(c, input, decision)
                     when .close?
                       close_outstanding(c, input, decision)
                       false
                     else
                       # Silent/Replan/Approve/Act：投递面零产出
                       # （Approve/Act 的用户面接线归 M5.3 管理面，本卡只产评估与记录）
                       false
                     end

          checkpoint = ::Sebas::Platform::Store::CheckpointRow.new(
            id: CommitmentEvaluator.checkpoint_id(c.id, input.reason, input.context_version),
            commitment_id: c.id, reason: input.reason, condition: input.condition,
            context_version: input.context_version,
            result: produced ? "notified" : checkpoint_result(decision),
            next_action: checkpoint_next_action(decision),
            evaluated_at: input.now.to_rfc3339
          )
          @store.insert_checkpoint?(checkpoint) # 幂等：同因同版本重复评估不产生第二行
          produced
        end

        # 各投一次（验收②）：同因同计划版本同上下文版本不重推（§3.3；不变式 1
        # 的读侧前置 guard，DB 触发器兜底）。跨版本或跨计划版本的新信息走
        # supersede——「新信息更新原通知，不重复堆叠」（§3.3），scheduled 唯一
        # 索引由此不撞（#360 review ③：投递 id 纳入 plan_version，计划版本独立
        # 前进不被旧计划投递 id 抑制）。新投递 scheduled 态，渠道面消费归 M5.2
        # 后续包。
        private def deliver_once(c : ::Sebas::Platform::Store::CommitmentRow,
                                 input : Input, decision : Decision) : Bool
          delivery_id = "dlv:#{c.id}:#{input.reason}:p#{c.plan_version}:v#{input.context_version}"
          return false unless @store.delivery?(delivery_id).nil? # 同因同计划同版本已投过
          pending = @store.pending_delivery_for(c.id)
          if pending && pending.trigger_reason == input.reason &&
             pending.plan_version == c.plan_version &&
             delivery_version(pending.id) == input.context_version
            Log.info { "同因同版本已有未决投递 #{pending.id}：不重推" }
            return false
          end
          reminder_id = "rem:#{c.id}:#{input.reason}:p#{c.plan_version}:v#{input.context_version}"
          if @store.reminder?(reminder_id).nil?
            @store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
              id: reminder_id, commitment_id: c.id, why: decision.reason,
              escalate_budget: 0, due_at: c.due_at, state: "pending",
              created_at: input.now.to_rfc3339
            ))
          end
          new_row = ::Sebas::Platform::Store::DeliveryRow.new(
            id: delivery_id, reminder_id: reminder_id, commitment_id: c.id,
            trigger_reason: input.reason, plan_version: c.plan_version.to_i64,
            channel: "internal", state: "scheduled", supersedes: nil,
            sent_at: nil, created_at: input.now.to_rfc3339
          )
          if pending
            @store.supersede_delivery!(pending.id, new_row) # 新信息更新原通知
          else
            @store.insert_delivery(new_row)
          end
          true
        end

        # 投递 id 尾段版本解析（评估器自产 id 的确定性文法 dlv:…:reason:v<N>）：
        # 「不重推」判定须含上下文版本——同因同计划但版本前进的投递要走
        # supersede（新信息更新原通知）。非本评估器产的 id 解析失败返回 nil，
        # 视为不同版本（走 supersede，保守不堆叠）。
        private def delivery_version(id : String) : Int64?
          id.match(/:v(\d+)\z/).try(&.[1].to_i64?)
        end

        # 完成收口（验收③「完成后再到点无提醒（迟到提醒为零）」）：
        # ①迁移 completed（调用侧保证当前态可直达，Close 判定已挡）；
        # ②取消未决提醒（pending → cancelled）；③收口未投递（scheduled → superseded）。
        def close_outstanding(c : ::Sebas::Platform::Store::CommitmentRow,
                              input : Input, decision : Decision) : Nil
          if c.state != "completed" && c.state != "cancelled"
            @store.transition_commitment!(c.id, "completed")
          end
          @store.pending_reminders_for(c.id).each do |reminder|
            @store.cancel_reminder!(reminder.id)
          end
          if (pending = @store.pending_delivery_for(c.id)) && pending.state == "scheduled"
            @store.transition_delivery!(pending.id, "scheduled", "superseded")
          end
          Log.info { "承诺 #{c.id} 收口：未决提醒与未投递已关闭（#{decision.reason}）" }
        end

        private def checkpoint_result(decision : Decision) : String
          case decision.action
          when .silent?  then "silent"
          when .remind?  then "notified"
          when .approve? then "action_required"
          when .act?     then "action_required"
          when .replan?  then "notified"
          else                "condition_met" # close：完成收口
          end
        end

        private def checkpoint_next_action(decision : Decision) : String?
          case decision.action
          when .replan? then "reschedule"
          when .close?  then "none"
          end # 其余动作无 next_action：case 无匹配即 nil
        end
      end
    end
  end
end
