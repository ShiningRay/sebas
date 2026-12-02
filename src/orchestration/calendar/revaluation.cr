require "json"
require "../../platform/store/store"
require "../../platform/time_semantics"
require "../../log"
require "../evaluator"
require "./sync_engine"

# 外部变化 → 评估 → 重估链路（M6.3-WP1，#84）。
#
# 契约来源：commitments-calendar-integration.md §6.2–§6.4；
# calendar-adapter-contract.md §1、§6、§6.1、§7；
# commitments-calendar-semantics.md §2.10–§2.11、§3.2、§4.1–§4.3。
#
# 核心不变量：
# 1. 外部变化只触发评估，绝不直接通知、绝不自动修改 Commitment 或 WorkSession；
# 2. 影响判定首版严格仅按显式 ExternalLink（绝不做启发式推断）；
# 3. 批量变化经 SyncEngine#coalescer 合并为单条 EvaluationTrigger 后，每个受影响
#    Commitment 本批次至多执行 1 次评估、产出 1 条带原因的「旧计划 → 新建议 → 原因」建议；
# 4. 外部改期/取消/完成或链路撤销使既有未投递 Reminder/Delivery 失效时，精准撤销
#    pending Reminder（→ cancelled）与 scheduled Delivery（→ superseded），绝不篡改已发送
#    历史（sent/seen）或无变化静默场景下的有效未来提醒；
# 5. 已接受（accepted）、已发生（started/completed 或 start_at <= now）、临近开始
#    （距开始 <= imminent_lock_window）的工作会话默认锁定；涉及他人的外部会议、邀请、
#    取消、改期及锁定项修改默认 requires_confirmation = true；
# 6. stale/conflicted/partial_failure/unknown 失败态下禁止基于过期/未知镜像生成自动重排建议；
# 7. 跨账户 busy_only 隐私护栏：容量计算与原因文本绝不泄露外部事件标题、描述、参与者或地点。
module Sebas
  module Orchestration
    module Calendar
      # 工作会话只读快照（供锁定判定、时长估算与展示消费；重估器绝不修改 WorkSession）
      record WorkSessionSnapshot,
        id : String,
        commitment_id : String,
        start_at : String,
        end_at : String,
        status : String = "proposed",
        involves_others : Bool = false do
        def duration_minutes : Int64
          s = ::Time.parse_rfc3339(start_at).to_utc
          e = ::Time.parse_rfc3339(end_at).to_utc
          diff = (e - s).total_minutes.to_i64
          diff > 0 ? diff : 0_i64
        rescue Time::Format::Error
          0_i64
        end
      end

      # 默认锁定原因（提案 §6.3：已接受 / 已发生 / 临近开始默认锁定）
      enum LockReason
        Accepted
        Occurred
        Imminent

        def label : String
          case self
          when Accepted then "已接受的安排"
          when Occurred then "已开始或已发生的安排"
          when Imminent then "临近开始的安排"
          else               "锁定安排"
          end
        end
      end

      # 用户对重估建议可执行的操作选项（提案 §6.3：允许接受 / 修改 / 撤销）
      enum ProposalAction
        Accept
        Modify
        Undo

        def to_wire : String
          case self
          when Accept then "accept"
          when Modify then "modify"
          when Undo   then "undo"
          else             "undo"
          end
        end
      end

      # 计划快照（三段展示中「旧计划」与「新建议」共用结构化形态）
      record PlanSnapshot,
        commitment_id : String,
        commitment_state : String,
        due_at : String?,
        prepare_window_seconds : Int64?,
        prepare_start_at : String?,
        work_session_ids : Array(String),
        external_time_window : String?,
        capacity_minutes_remaining : Int64? do
        def summary_text : String
          parts = ["状态=#{commitment_state}"]
          parts << "截止=#{due_at || "未设"}"
          if pw = prepare_window_seconds
            parts << "准备窗=#{pw}s(起点=#{prepare_start_at || "未知"})"
          end
          unless work_session_ids.empty?
            parts << "工作会话=#{work_session_ids.join(",")}"
          end
          if ext = external_time_window
            parts << "外部时段=#{ext}"
          end
          if cap = capacity_minutes_remaining
            parts << "剩余可用容量=#{cap}分钟"
          end
          parts.join("；")
        end
      end

      # 单条重估建议（「旧计划 → 新建议 → 原因」三段展示 + 锁定/确认/撤销审计结果）
      record RevaluationProposal,
        id : String,
        batch_id : String,
        commitment_id : String,
        old_plan : PlanSnapshot,
        suggested_plan : PlanSnapshot,
        reasons : Array(String),
        locked : Bool,
        lock_reasons : Array(LockReason),
        requires_confirmation : Bool,
        confirmation_reasons : Array(String),
        available_actions : Array(ProposalAction),
        revoked_reminder_ids : Array(String),
        revoked_delivery_ids : Array(String),
        notified : Bool,
        checkpoint_id : String,
        reconcile_status : String do
        # 确定性人读三段展示（「旧计划 → 新建议 → 原因」+ 锁定与确认约束）
        def render_three_part : String
          lines = [
            "旧计划：#{old_plan.summary_text}",
            "新建议：#{suggested_plan.summary_text}",
            "原因：#{reasons.join("；")}",
          ]
          if locked
            lines << "锁定状态：已锁定（#{lock_reasons.map(&.label).uniq!.join("、")}，禁止自动移动）"
          end
          if requires_confirmation
            lines << "确认要求：需人工确认（#{confirmation_reasons.uniq.join("、")}）"
          end
          lines << "可选操作：#{available_actions.map(&.to_wire).join(" / ")}"
          lines.join("\n")
        end
      end

      # 单批次重估执行报告
      record RevaluationReport,
        batch_id : String,
        evaluated_at : String,
        reconcile_status : String,
        evaluated_commitments : Int32,
        proposals : Array(RevaluationProposal),
        silent_commitments : Array(String),
        revoked_reminders : Int32,
        revoked_deliveries : Int32,
        notifications_emitted : Int32

      # 变化驱动重估管线：消费 SyncEngine 派发的 EvaluationTrigger，执行显式影响判定、
      # 条件/准备窗/容量/Checkpoint 重算、失效未投递提醒撤销与三段建议产出。
      class RevaluationPipeline
        Log = ::Sebas::Log.for("orchestration.calendar.revaluation")

        DEFAULT_IMMINENT_LOCK_WINDOW = 30.minutes

        # 镜像语义摘要（纯计算内部值，禁止携带标题/描述/参与者明文进展示面）
        private record MirrorFact,
          link : ::Sebas::Platform::Store::ExternalLinkRow,
          deleted : Bool,
          cancelled : Bool,
          todo_completed : Bool,
          involves_others : Bool,
          start_at : String?,
          end_at : String?,
          all_day : Bool,
          wall_start : String?,
          wall_end : String?,
          reconcile_status : String

        private record FactAssessment,
          has_decision_or_risk : Bool,
          invalidate_pending_reminders : Bool,
          suggested_due_at : String?,
          external_window_text : String?,
          reasons : Array(String),
          confirmation_reasons : Array(String)

        getter store : ::Sebas::Platform::Store::Store
        getter imminent_lock_window : Time::Span

        @work_sessions_provider : (String -> Array(WorkSessionSnapshot))
        @on_proposal : (RevaluationProposal -> Nil)?
        @clock : (-> Time)

        def initialize(
          @store : ::Sebas::Platform::Store::Store,
          @imminent_lock_window : Time::Span = DEFAULT_IMMINENT_LOCK_WINDOW,
          @work_sessions_provider : (String -> Array(WorkSessionSnapshot)) = ->(_cid : String) { [] of WorkSessionSnapshot },
          @on_proposal : (RevaluationProposal -> Nil)? = nil,
          @clock : (-> Time) = -> { Time.utc },
        )
          raise ArgumentError.new("imminent_lock_window must be non-negative") if @imminent_lock_window < Time::Span.zero
        end

        # 处理单条（或经 ChangeCoalescer 合并后的）EvaluationTrigger
        def handle_trigger(trigger : EvaluationTrigger, now : Time = @clock.call) : RevaluationReport
          evaluated_at = now.to_rfc3339
          # 严格仅按显式 ExternalLink 关联的 subject 判定影响范围（绝不做启发式推断）
          commitment_ids = extract_explicit_commitment_ids(trigger)

          proposals = [] of RevaluationProposal
          silent_ids = [] of String
          total_revoked_rem = 0
          total_revoked_dlv = 0
          total_notified = 0

          commitment_ids.each do |commitment_id|
            outcome = evaluate_single_commitment(trigger, commitment_id, now, evaluated_at)
            next if outcome.nil?
            if proposal = outcome[:proposal]
              proposals << proposal
              total_revoked_rem += proposal.revoked_reminder_ids.size
              total_revoked_dlv += proposal.revoked_delivery_ids.size
              total_notified += 1 if proposal.notified
              @on_proposal.try(&.call(proposal))
            else
              silent_ids << commitment_id
              total_revoked_rem += outcome[:revoked_rem]
              total_revoked_dlv += outcome[:revoked_dlv]
            end
          end

          RevaluationReport.new(
            batch_id: trigger.batch_id,
            evaluated_at: evaluated_at,
            reconcile_status: trigger.reconcile_status,
            evaluated_commitments: commitment_ids.size,
            proposals: proposals,
            silent_commitments: silent_ids,
            revoked_reminders: total_revoked_rem,
            revoked_deliveries: total_revoked_dlv,
            notifications_emitted: total_notified
          )
        end

        # ---- 单 Commitment 重估主流程 ----

        private def evaluate_single_commitment(trigger : EvaluationTrigger,
                                               commitment_id : String,
                                               now : Time,
                                               evaluated_at : String)
          commitment = @store.commitment?(commitment_id)
          return if commitment.nil?

          links = @store.external_links_for_subject("commitment", commitment_id)
          return if links.empty?

          # 幂等去重：同批次 batch_id 重复重放不重复发通知、不写第二条 Checkpoint
          chk_id = "chk:#{commitment.id}:external_change:#{trigger.batch_id}"
          if @store.checkpoints_for(commitment.id).any?(&.id.==(chk_id))
            return {proposal: nil.as(RevaluationProposal?), revoked_rem: 0, revoked_dlv: 0}
          end

          # 终态或暂候：绝不发新通知或改计划；终态仅收口残余失效未投递提醒
          if {"completed", "cancelled"}.includes?(commitment.state)
            rev_rem, rev_dlv = revoke_pending_reminders_and_deliveries(commitment.id)
            record_silent_checkpoint(commitment, chk_id, "closed_terminal", evaluated_at)
            return {proposal: nil.as(RevaluationProposal?), revoked_rem: rev_rem.size, revoked_dlv: rev_dlv.size}
          end
          if commitment.paused
            record_silent_checkpoint(commitment, chk_id, "paused_silent", evaluated_at)
            return {proposal: nil.as(RevaluationProposal?), revoked_rem: 0, revoked_dlv: 0}
          end

          sessions = @work_sessions_provider.call(commitment.id)
          facts = collect_mirror_facts(links, trigger)
          lock_reasons = detect_lock_reasons(sessions, now)
          locked = !lock_reasons.empty?

          old_cap = compute_remaining_capacity_minutes(commitment.due_at, now)
          old_plan = build_plan_snapshot(commitment, commitment.due_at, sessions, current_external_window_text(facts), old_cap)
          assessment = assess_external_facts(commitment, trigger, facts, sessions, lock_reasons, old_cap, now)

          # 无新决策/风险/冲突 → 静默续眠（T26：不发通知、不撤销既有有效提醒）
          unless assessment.has_decision_or_risk
            record_silent_checkpoint(commitment, chk_id, "no_impact_silent", evaluated_at)
            return {proposal: nil.as(RevaluationProposal?), revoked_rem: 0, revoked_dlv: 0}
          end

          proposal = build_and_persist_proposal(
            commitment, trigger, chk_id, old_plan, assessment,
            sessions, lock_reasons, locked, now, evaluated_at
          )
          {proposal: proposal.as(RevaluationProposal?), revoked_rem: proposal.revoked_reminder_ids.size, revoked_dlv: proposal.revoked_delivery_ids.size}
        end

        private def build_and_persist_proposal(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                               trigger : EvaluationTrigger,
                                               chk_id : String,
                                               old_plan : PlanSnapshot,
                                               assessment : FactAssessment,
                                               sessions : Array(WorkSessionSnapshot),
                                               lock_reasons : Array(LockReason),
                                               locked : Bool,
                                               now : Time,
                                               evaluated_at : String) : RevaluationProposal
          rev_rem, rev_dlv = if assessment.invalidate_pending_reminders
                               revoke_pending_reminders_and_deliveries(commitment.id)
                             else
                               {[] of String, [] of String}
                             end

          # 过期/未知/冲突/部分失败态或锁定项：绝不生成自动移动后的新时间，新建议保持原时间并显式要求确认
          degraded = degraded_status?(trigger.reconcile_status)
          revoked = trigger.reconcile_status == "revoked"
          suppress_notification = degraded || revoked
          effective_new_due = (suppress_notification || locked) ? commitment.due_at : (assessment.suggested_due_at || commitment.due_at)
          new_cap = compute_remaining_capacity_minutes(effective_new_due, now)
          suggested_plan = build_plan_snapshot(
            commitment, effective_new_due, sessions,
            assessment.external_window_text, new_cap
          )

          confirm_reasons = assessment.confirmation_reasons.dup
          if locked
            confirm_reasons << "存在默认锁定安排（#{lock_reasons.map(&.label).uniq!.join("、")}）"
          end
          requires_confirm = !confirm_reasons.empty?

          # 写入 Checkpoint 与至多 1 条去重通知（严禁改写 Commitment 或 WorkSession）；
          # §6/§6.1：degraded 态保留既有待对账提醒；revoked 态已撤销该链路未投递提醒，
          # 两者均不得再新建 scheduled Delivery，仅经 Proposal 与 Checkpoint 上报。
          context_ver = next_context_version(commitment.id)
          notified = if suppress_notification
                       false
                     else
                       emit_proposal_notification(
                         commitment, trigger, context_ver, old_plan, suggested_plan,
                         assessment.reasons, requires_confirm, now
                       )
                     end
          @store.insert_checkpoint?(::Sebas::Platform::Store::CheckpointRow.new(
            id: chk_id,
            commitment_id: commitment.id,
            reason: "external_change",
            condition: suppress_notification ? "needs_user" : "plan_invalidated",
            context_version: context_ver,
            result: notified ? "notified" : "action_required",
            next_action: suppress_notification ? "escalate" : "reschedule",
            evaluated_at: evaluated_at
          ))

          proposal = RevaluationProposal.new(
            id: "prop:#{commitment.id}:#{trigger.batch_id}",
            batch_id: trigger.batch_id,
            commitment_id: commitment.id,
            old_plan: old_plan,
            suggested_plan: suggested_plan,
            reasons: assessment.reasons.uniq,
            locked: locked,
            lock_reasons: lock_reasons.uniq,
            requires_confirmation: requires_confirm,
            confirmation_reasons: confirm_reasons.uniq,
            available_actions: [ProposalAction::Accept, ProposalAction::Modify, ProposalAction::Undo],
            revoked_reminder_ids: rev_rem,
            revoked_delivery_ids: rev_dlv,
            notified: notified,
            checkpoint_id: chk_id,
            reconcile_status: trigger.reconcile_status
          )

          record_proposal_audit(proposal)
          proposal
        end

        # ---- 影响评估（改期 / 取消 / To Do 完成 / 准备窗 / 容量 / 失败态）----

        private def assess_external_facts(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                          trigger : EvaluationTrigger,
                                          facts : Array(MirrorFact),
                                          sessions : Array(WorkSessionSnapshot),
                                          lock_reasons : Array(LockReason),
                                          remaining_cap_min : Int64?,
                                          now : Time) : FactAssessment
          reasons = [] of String
          confirm_reasons = [] of String
          invalidate_reminders = false
          suggested_due : String? = nil

          # 1. 失败/过期/撤销对账态（calendar-adapter-contract.md §6/§6.1）
          if trigger.reconcile_status == "revoked"
            reasons << "外部连接器授权已撤销或集合已停用，保留本地承诺，未投递提醒已撤销"
            confirm_reasons << "外部连接器撤销需人工确认后续跟进方式"
            return FactAssessment.new(
              has_decision_or_risk: true,
              invalidate_pending_reminders: true,
              suggested_due_at: nil,
              external_window_text: current_external_window_text(facts),
              reasons: reasons,
              confirmation_reasons: confirm_reasons
            )
          end

          if degraded_status?(trigger.reconcile_status)
            reasons << "外部镜像处于 #{trigger.reconcile_status} 状态，暂缓自动重排建议，待对账恢复后确认"
            confirm_reasons << "镜像状态不可靠（#{trigger.reconcile_status}）需人工确认"
            return FactAssessment.new(
              has_decision_or_risk: true,
              invalidate_pending_reminders: false,
              suggested_due_at: nil,
              external_window_text: current_external_window_text(facts),
              reasons: reasons,
              confirmation_reasons: confirm_reasons
            )
          end

          # 2. 逐条检查关联镜像事实（严禁泄露外部标题/描述/参与者明文）
          facts.each do |fact|
            fact_inv, fact_due = evaluate_mirror_fact(commitment, fact, now, reasons, confirm_reasons)
            invalidate_reminders = true if fact_inv
            suggested_due = fact_due if fact_due
          end

          # 3. 涉及他人的本地 WorkSession
          if sessions.any?(&.involves_others)
            confirm_reasons << "关联工作会话涉及他人协作"
          end

          # 4. 容量挤压检查（基于跨账户 busy_only 匿名忙碌时段扣除，不透出详情）
          required_min = sessions.sum(&.duration_minutes)
          if required_min > 0 && remaining_cap_min && remaining_cap_min < required_min
            reasons << "外部忙碌时段挤压导致可用容量不足（剩余 #{remaining_cap_min} 分钟 < 计划工作会话 #{required_min} 分钟）"
            confirm_reasons << "容量缺口需人工决策（改期/缩范围/退回 Inbox）"
          end

          # 5. 锁定项风险提示
          if !reasons.empty? && !lock_reasons.empty?
            reasons << "已有锁定工作会话（#{lock_reasons.map(&.label).uniq!.join("、")}），建议仅作参考不自动移动"
          end

          FactAssessment.new(
            has_decision_or_risk: !reasons.empty?,
            invalidate_pending_reminders: invalidate_reminders,
            suggested_due_at: suggested_due,
            external_window_text: current_external_window_text(facts),
            reasons: reasons,
            confirmation_reasons: confirm_reasons
          )
        end

        private def evaluate_mirror_fact(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                         fact : MirrorFact, now : Time,
                                         reasons : Array(String),
                                         confirm_reasons : Array(String)) : Tuple(Bool, String?)
          confirm_reasons << "关联外部日程涉及他人会议或邀请" if fact.involves_others
          if fact.deleted || fact.cancelled
            reasons << "关联外部日程已取消或删除（本地承诺保留，未自动关闭）"
            confirm_reasons << "外部日程取消/删除需确认是否同步调整承诺"
            return {true, nil}
          end
          if fact.todo_completed
            reasons << "关联外部 TODO 已完成（本地承诺保持原态，待确认是否收口）"
            confirm_reasons << "外部 TODO 完成需人工确认承诺完成证据"
            return {true, nil}
          end
          if (ext_start = fact.start_at) && rescheduled?(commitment.due_at, ext_start)
            reasons << "关联外部日程改期（原截止 #{commitment.due_at || "未设"} → 新外部时刻 #{ext_start}），原有准备提醒已失效"
            confirm_reasons << "外部改期调整计划需确认"
            check_prepare_window_pressure(commitment, ext_start, now, reasons)
            return {true, ext_start}
          end
          if fact.all_day && (ws = fact.wall_start) && rescheduled_all_day?(commitment, ws)
            reasons << "关联外部全天日程日期变更为 #{ws}，原有准备提醒已失效"
            confirm_reasons << "外部全天日程改期需确认"
            return {true, nil}
          end
          {false, nil}
        end

        private def check_prepare_window_pressure(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                                  new_due : String, now : Time,
                                                  reasons : Array(String)) : Nil
          pw = parse_prepare_window_seconds(commitment.prepare_window)
          return if pw.nil?
          due_t = ::Time.parse_rfc3339(new_due).to_utc
          prep_start = due_t - pw.seconds
          if now >= prep_start
            reasons << "重算后的准备窗口（起点 #{prep_start.to_rfc3339}）已临近或已过，需立即确认"
          end
        rescue Time::Format::Error
        end

        # ---- 失效未投递 Reminder / Delivery 精准撤销（验收②，绝不碰 sent/seen 历史）----

        private def revoke_pending_reminders_and_deliveries(commitment_id : String) : Tuple(Array(String), Array(String))
          revoked_rem = [] of String
          revoked_dlv = [] of String

          @store.pending_reminders_for(commitment_id).each do |reminder|
            @store.cancel_reminder!(reminder.id)
            revoked_rem << reminder.id
          end

          if (pending = @store.pending_delivery_for(commitment_id)) && pending.state == "scheduled"
            @store.transition_delivery!(pending.id, "scheduled", "superseded")
            revoked_dlv << pending.id
          end

          {revoked_rem, revoked_dlv}
        end

        # ---- 去重通知写入（遵循不变式 1：同一意图最多 1 个未决通知）----

        private def emit_proposal_notification(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                               trigger : EvaluationTrigger,
                                               context_version : Int64,
                                               old_plan : PlanSnapshot,
                                               suggested_plan : PlanSnapshot,
                                               reasons : Array(String),
                                               requires_confirm : Bool,
                                               now : Time) : Bool
          # stale/conflicted/partial_failure/unknown 仅当确实需人工确认时产出 1 条提示，
          # 不把旧计划当新排程自动下发
          delivery_id = "dlv:#{commitment.id}:external_change:p#{commitment.plan_version}:v#{context_version}"
          return false unless @store.delivery?(delivery_id).nil?

          reminder_id = "rem:#{commitment.id}:external_change:p#{commitment.plan_version}:v#{context_version}"
          why = "旧计划：#{old_plan.summary_text} -> 新建议：#{suggested_plan.summary_text} | 原因：#{reasons.uniq.join("；")}"
          why = "#{why}（需确认）" if requires_confirm

          if @store.reminder?(reminder_id).nil?
            @store.insert_reminder(::Sebas::Platform::Store::ReminderRow.new(
              id: reminder_id,
              commitment_id: commitment.id,
              why: why,
              escalate_budget: 0,
              due_at: suggested_plan.due_at,
              state: "pending",
              created_at: now.to_rfc3339
            ))
          end

          new_delivery = ::Sebas::Platform::Store::DeliveryRow.new(
            id: delivery_id,
            reminder_id: reminder_id,
            commitment_id: commitment.id,
            trigger_reason: "external_change",
            plan_version: commitment.plan_version.to_i64,
            channel: "internal",
            state: "scheduled",
            supersedes: nil,
            sent_at: nil,
            created_at: now.to_rfc3339
          )
          if pending = @store.pending_delivery_for(commitment.id)
            @store.supersede_delivery!(pending.id, new_delivery)
          else
            @store.insert_delivery(new_delivery)
          end
          true
        end

        # ---- 跨账户匿名忙碌容量计算（仅消费 busy=true 区间，绝不触碰标题/描述/参与者）----

        private def compute_remaining_capacity_minutes(due_at : String?, now : Time) : Int64?
          return if due_at.nil? || due_at.strip.empty?
          due_t = ::Time.parse_rfc3339(due_at).to_utc
          return 0_i64 if due_t <= now
          total_minutes = (due_t - now).total_minutes.to_i64

          intervals = collect_busy_intervals(now, due_t)
          merged = merge_intervals(intervals)
          busy_seconds = merged.sum { |seg| (seg[1] - seg[0]).total_seconds }
          busy_minutes = (busy_seconds / 60.0).ceil.to_i64
          remaining = total_minutes - busy_minutes
          remaining > 0 ? remaining : 0_i64
        rescue Time::Format::Error
          nil
        end

        private def collect_busy_intervals(win_start : Time, win_end : Time) : Array(Tuple(Time, Time))
          intervals = [] of Tuple(Time, Time)
          @store.external_collections(enabled_only: true).each do |col|
            col_loc = anchor_location(col.default_tz)
            @store.live_instances(col.provider, col.account_id, col.collection_id).each do |inst|
              next unless inst.busy == true
              if bounds = instance_busy_bounds(inst, col_loc)
                s_t, e_t = bounds
                next if e_t <= win_start || s_t >= win_end || e_t <= s_t
                clipped_s = s_t < win_start ? win_start : s_t
                clipped_e = e_t > win_end ? win_end : e_t
                intervals << {clipped_s, clipped_e}
              end
            end
          end
          intervals
        end

        private def instance_busy_bounds(inst : ::Sebas::Platform::Store::ExternalInstanceRow,
                                         col_loc : ::Time::Location) : Tuple(Time, Time)?
          if inst.all_day
            return all_day_busy_bounds(inst.wall_start, inst.wall_end, col_loc)
          end
          s_str = inst.start_at
          e_str = inst.end_at
          return if s_str.nil? || e_str.nil?
          {::Time.parse_rfc3339(s_str).to_utc, ::Time.parse_rfc3339(e_str).to_utc}
        rescue Time::Format::Error
          nil
        end

        # 全天忙碌事件（all_day=true && busy=true，start_at=nil）：按集合 default_tz（兜底 UTC）
        # 将 [wall_start, wall_end || next_day(wall_start)] 投影为精确 UTC 区间参与容量扣减
        private def all_day_busy_bounds(wall_start : String?, wall_end : String?,
                                        loc : ::Time::Location) : Tuple(Time, Time)?
          start_date = parse_local_date(wall_start)
          return if start_date.nil?
          end_date = parse_local_date(wall_end) || ::Sebas::Platform::TimeSemantics.next_day(start_date)
          end_date = ::Sebas::Platform::TimeSemantics.next_day(start_date) if end_date <= start_date
          s_t = ::Sebas::Platform::TimeSemantics.day_anchor(start_date, loc).to_utc
          e_t = ::Sebas::Platform::TimeSemantics.day_anchor(end_date, loc).to_utc
          {s_t, e_t}
        rescue ::Sebas::Platform::TimeSemantics::GapError | ArgumentError
          nil
        end

        private def parse_local_date(raw : String?) : ::Sebas::Platform::TimeSemantics::LocalDate?
          return if raw.nil?
          match = raw.strip.match(/\A(\d{4})-(\d{2})-(\d{2})/)
          return if match.nil?
          date = ::Sebas::Platform::TimeSemantics::LocalDate.new(match[1].to_i, match[2].to_i, match[3].to_i)
          lw = ::Sebas::Platform::TimeSemantics::LocalWall.new(date.year, date.month, date.day)
          ::Sebas::Platform::TimeSemantics.valid_wall?(lw) ? date : nil
        end

        private def anchor_location(tz_name : String?) : ::Time::Location
          trimmed = tz_name.try(&.strip)
          return ::Time::Location::UTC if trimmed.nil? || trimmed.empty?
          ::Time::Location.load(trimmed)
        rescue ::Time::Location::InvalidLocationNameError | ::Time::Location::InvalidTimezoneOffsetError | ::Time::Location::InvalidTZDataError
          ::Time::Location::UTC
        end

        private def merge_intervals(intervals : Array(Tuple(Time, Time))) : Array(Tuple(Time, Time))
          return intervals if intervals.size <= 1
          sorted = intervals.sort_by { |seg| {seg[0].to_unix, seg[1].to_unix} }
          merged = [sorted.first]
          sorted[1..].each do |seg|
            prev = merged.last
            if seg[0] <= prev[1]
              merged[-1] = {prev[0], seg[1] > prev[1] ? seg[1] : prev[1]}
            else
              merged << seg
            end
          end
          merged
        end

        # ---- 锁定判定、外部事实读取与隐私脱敏辅助 ----

        private def detect_lock_reasons(sessions : Array(WorkSessionSnapshot), now : Time) : Array(LockReason)
          reasons = [] of LockReason
          sessions.each do |session|
            status = session.status.downcase
            reasons << LockReason::Accepted if status == "accepted"
            if status == "started" || status == "completed"
              reasons << LockReason::Occurred
              next
            end
            begin
              start_t = ::Time.parse_rfc3339(session.start_at).to_utc
              if start_t <= now
                reasons << LockReason::Occurred
              elsif (start_t - now) <= @imminent_lock_window
                reasons << LockReason::Imminent
              end
            rescue Time::Format::Error
            end
          end
          reasons.uniq!
        end

        private def collect_mirror_facts(links : Array(::Sebas::Platform::Store::ExternalLinkRow),
                                         trigger : EvaluationTrigger) : Array(MirrorFact)
          # 多条 ExternalLink 挂在同一 Commitment 时，优先聚焦本批次 trigger.changes 命中的资源，
          # 避免未发生变化的另一条辅助链接误覆写 suggested_due；无资源级命中时回退全部非撤销链接。
          active_links = links.reject { |link| link.sync_state == "revoked" && trigger.reconcile_status != "revoked" }
          changed_keys = trigger.changes.map { |chg| {chg.provider, chg.account_id, chg.collection_id, chg.resource_id} }.to_set
          matched = active_links.select do |link|
            changed_keys.includes?({link.provider, link.account_id, link.collection_id, link.resource_id})
          end
          target_links = matched.empty? ? active_links : matched

          facts = [] of MirrorFact
          target_links.each do |link|
            res = @store.external_resource?(link.provider, link.account_id, link.collection_id, link.resource_id)
            inst = @store.external_instance?(link.provider, link.account_id, link.collection_id,
              link.resource_id, link.original_recurrence_key)
            deleted = res.nil? || !res.deleted_at.nil? || inst.nil? || !inst.deleted_at.nil?
            raw_payload = res.try(&.raw_payload) || ""
            raw_flags = inspect_raw_social_and_cancel_flags(raw_payload)
            cancelled = raw_flags[:cancelled]
            todo_completed = (inst.try(&.kind) == "todo" && inst.try(&.todo_state) == "completed")

            facts << MirrorFact.new(
              link: link,
              deleted: deleted,
              cancelled: cancelled,
              todo_completed: todo_completed,
              involves_others: raw_flags[:involves_others],
              start_at: inst.try(&.start_at),
              end_at: inst.try(&.end_at),
              all_day: inst.try(&.all_day) || false,
              wall_start: inst.try(&.wall_start),
              wall_end: inst.try(&.wall_end),
              reconcile_status: trigger.reconcile_status
            )
          end
          facts
        end

        # 仅探测结构化布尔标记（是否已取消、是否涉及他人会议/邀请），绝不提取标题/描述/邮箱明文
        private def inspect_raw_social_and_cancel_flags(raw_payload : String) : NamedTuple(cancelled: Bool, involves_others: Bool)
          return {cancelled: false, involves_others: false} if raw_payload.strip.empty?
          if raw_payload.lstrip.starts_with?('{')
            return inspect_json_raw_flags(raw_payload)
          end
          inspect_ics_raw_flags(raw_payload)
        end

        # iCalendar (.ics) 探测：严格跳过嵌套 VALARM 块且仅认 ATTENDEE（避免单人 ORGANIZER 误报）
        private def inspect_ics_raw_flags(raw_payload : String) : NamedTuple(cancelled: Bool, involves_others: Bool)
          cancelled = false
          involves_others = false
          in_valarm = false
          raw_payload.each_line(chomp: true) do |line|
            upper = line.strip.upcase
            if upper == "BEGIN:VALARM"
              in_valarm = true
              next
            elsif upper == "END:VALARM"
              in_valarm = false
              next
            end
            next if in_valarm
            cancelled = true if upper == "STATUS:CANCELLED"
            involves_others = true if upper.starts_with?("ATTENDEE")
          end
          {cancelled: cancelled, involves_others: involves_others}
        end

        private def inspect_json_raw_flags(raw_payload : String) : NamedTuple(cancelled: Bool, involves_others: Bool)
          parsed_hash = ::JSON.parse(raw_payload).as_h?
          return {cancelled: false, involves_others: false} if parsed_hash.nil?

          status = parsed_hash["status"]?.try(&.as_s?).try(&.downcase)
          cancelled = (status == "cancelled") || (parsed_hash["isCancelled"]?.try(&.as_bool?) == true)
          attendees = parsed_hash["attendees"]?.try(&.as_a?)
          has_others = !attendees.nil? && attendees.any? do |att|
            att_hash = att.as_h?
            next false if att_hash.nil?
            att_hash["self"]?.try(&.as_bool?) != true
          end
          {cancelled: cancelled, involves_others: has_others}
        rescue ::JSON::ParseException
          {cancelled: false, involves_others: false}
        end

        private def extract_explicit_commitment_ids(trigger : EvaluationTrigger) : Array(String)
          ids = [] of String
          trigger.affected_subjects.each do |subject|
            if subject.subject_type == "commitment"
              ids << subject.subject_id unless ids.includes?(subject.subject_id)
            end
          end
          ids.sort!
        end

        private def build_plan_snapshot(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                        due_at : String?,
                                        sessions : Array(WorkSessionSnapshot),
                                        external_window : String?,
                                        remaining_cap_min : Int64?) : PlanSnapshot
          pw = parse_prepare_window_seconds(commitment.prepare_window)
          prep_start = compute_prepare_start(due_at, pw)
          PlanSnapshot.new(
            commitment_id: commitment.id,
            commitment_state: commitment.state,
            due_at: due_at,
            prepare_window_seconds: pw,
            prepare_start_at: prep_start,
            work_session_ids: sessions.map(&.id),
            external_time_window: external_window,
            capacity_minutes_remaining: remaining_cap_min
          )
        end

        private def parse_prepare_window_seconds(raw : String?) : Int64?
          return if raw.nil?
          val = raw.strip.to_i64?
          return if val.nil? || val < 0
          val
        end

        private def compute_prepare_start(due_at : String?, pw_seconds : Int64?) : String?
          return if due_at.nil? || pw_seconds.nil?
          (::Time.parse_rfc3339(due_at).to_utc - pw_seconds.seconds).to_rfc3339
        rescue Time::Format::Error
          nil
        end

        private def current_external_window_text(facts : Array(MirrorFact)) : String?
          parts = [] of String
          facts.each do |fact|
            if fact.deleted || fact.cancelled
              parts << "已取消/删除"
            elsif fact.all_day && (ws = fact.wall_start)
              parts << (fact.wall_end ? "#{ws}..#{fact.wall_end}" : ws)
            elsif s = fact.start_at
              parts << (fact.end_at ? "#{s}..#{fact.end_at}" : s)
            end
          end
          parts.empty? ? nil : parts.uniq.join(", ")
        end

        private def rescheduled?(old_due : String?, new_start : String) : Bool
          return true if old_due.nil? || old_due.strip.empty?
          ::Time.parse_rfc3339(old_due).to_utc != ::Time.parse_rfc3339(new_start).to_utc
        rescue Time::Format::Error
          old_due != new_start
        end

        private def rescheduled_all_day?(commitment : ::Sebas::Platform::Store::CommitmentRow, wall_start : String) : Bool
          if (dw = commitment.due_wall) && !dw.strip.empty?
            return !dw.strip.starts_with?(wall_start)
          end
          old_due = commitment.due_at
          return true if old_due.nil? || old_due.strip.empty?
          !old_due.starts_with?(wall_start)
        end

        private def degraded_status?(status : String) : Bool
          {"stale", "conflicted", "partial_failure", "unknown"}.includes?(status)
        end

        private def next_context_version(commitment_id : String) : Int64
          existing = @store.checkpoints_for(commitment_id)
          max_ver = existing.max_of?(&.context_version) || 0_i64
          max_ver + 1_i64
        end

        private def record_silent_checkpoint(commitment : ::Sebas::Platform::Store::CommitmentRow,
                                             chk_id : String, note : String,
                                             evaluated_at : String) : Nil
          ver = next_context_version(commitment.id)
          @store.insert_checkpoint?(::Sebas::Platform::Store::CheckpointRow.new(
            id: chk_id,
            commitment_id: commitment.id,
            reason: "external_change",
            condition: note,
            context_version: ver,
            result: "silent",
            next_action: nil,
            evaluated_at: evaluated_at
          ))
        end

        private def record_proposal_audit(proposal : RevaluationProposal) : Nil
          payload = ::JSON.build do |json|
            json.object do
              json.field "proposal_id", proposal.id
              json.field "batch_id", proposal.batch_id
              json.field "commitment_id", proposal.commitment_id
              json.field "locked", proposal.locked
              json.field "requires_confirmation", proposal.requires_confirmation
              json.field "revoked_reminders", proposal.revoked_reminder_ids.size
              json.field "revoked_deliveries", proposal.revoked_delivery_ids.size
              json.field "notified", proposal.notified
              json.field "reconcile_status", proposal.reconcile_status
            end
          end
          @store.ledger_append("revaluation:#{proposal.commitment_id}", "revaluation.proposal", payload)
        end
      end
    end
  end
end
