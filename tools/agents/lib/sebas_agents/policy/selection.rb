# frozen_string_literal: true

module SebasAgents
  module Policy
    # 选卡策略：同一快照必须得到同一动作。无网络、无 Git、无模型调用。
    #
    # 两条公开入口共用同一路由与同一 milestone 评估结果（单一事实源）：
    # - `select_action`：单一动作（§4 输出契约），excluded 只含 issue/reason；
    # - `plan`（M4x-Parallel-WP1，#218）：只读多候选视图，返回全部就绪候选
    #   与带枚举码的排除集（reason=枚举码，detail=与 next 一致的人类可读
    #   原因），容量取快照的 capacity（缺省 1）。无在途动作时首选与 next
    #   恒等；有在途动作时 next_action 仍为该动作，剩余容量内的新卡候选继续
    #   返回（派发模式）。invalid_plan 仍全局停止：里程碑/并行轨评估出的
    #   invalid_plan 会覆盖在途动作成为 next_action。
    module Selection
      require "set"

      # design 卡由 Scribe 执行，与 tracking / manual 一样不进 Implementer 选卡。
      # kind 由互斥 label 表达（#331）：无 kind label 即 work_package。
      NON_WORK_KINDS = %w[tracking manual design].freeze

      # 兼容别名：逐租约动作与动作构造器的定义在 Routing（#221 拆分）。
      LeaseAction = Routing::LeaseAction

      # 单个 milestone 的评估结果（select_action 与 plan 共用）。
      # excluded 条目：{issue:, reason:, code:}——reason 与 next 的 excluded
      # 文本逐字一致，code 是 plan 的枚举码（depends_on_unmet/has_pr/
      # needs_human/already_in_progress/...）。
      MilestoneOutcome = Data.define(
        :milestone, :label, :ready, :excluded, :metadata_gaps,
        :candidate_count, :blocked_reason, :invalid_reason
      )

      module_function

      # ---- 入口一：单一动作（§4 输出契约）----

      def select_action(snapshot, record: nil, records: [], coordinator_id: nil)
        routing = Routing.routing(snapshot, record, records: records)
        return routing.action if routing.action

        observed = routing.observed
        milestones = routing.milestones

        state, milestone = Milestones.active(milestones, open_issue_counts: open_counts(snapshot, milestones),
          work_issue_counts: work_counts(snapshot, milestones))
        case state
        when :idle
          return action("idle", observed, "所有主线 milestone 均已收口")
        when :handoff_release
          # 主线 open 卡已清 = 该进发版门禁。这里不能跑去并行轨，否则发版收口被永久跳过。
          return action("handoff_release", observed, "主线工作卡已清、仍有 open milestone，进入门禁/发版收口")
        end

        active_leases = Scope.leases_of(snapshot.in_progress_issues)
        main_action = milestone_action(
          evaluate_milestone(milestone, snapshot, "active 主线", active_leases: active_leases,
            coordinator_login: login_for(snapshot, coordinator_id)), observed)
        # 只有「暂时没有就绪卡」才允许并行轨补位。
        # invalid_plan 是配置错误，必须暴露给 Maintainer，不能靠换轨掩盖。
        return main_action unless main_action.action == "blocked"

        select_parallel(snapshot, milestones, observed, active_leases: active_leases,
          coordinator_id: coordinator_id) || main_action
      end

      # ---- 入口二：只读多候选视图（M4x-Parallel-WP1，#218）----

      # 返回 Data(next_action:, next_issue:, ready:, excluded:, invalid_reason:, milestone:)。
      # ready 为全部就绪候选（含注入的 automation），按计划顺序升序；
      # excluded 条目 {issue:, reason: 枚举码, detail: 与 next 一致的原因文本}。
      # 路由与 milestone 解析和 select_action 逐分支一致：无在途动作时首选
      # 恒等由共用 evaluate_milestone 结果构造保证。
      #
      # 派发模式（coordinator）：除 invalid_plan 外，在途动作不再提前清空候选。
      # next_action 仍是在途动作（无更晚的 invalid_plan 覆盖时与 next 恒等），
      # 但剩余容量还能认领的新卡继续出现在 ready 里；release_ready 清理已合并
      # 租约时同轮即可看到下一批工作。容量已满（wait）没有剩余槽位，保持空候选。
      def plan(snapshot, record: nil, records: [], coordinator_id: nil)
        routing = Routing.routing(snapshot, record, records: records)
        pending = routing.action

        if pending && pending.action == "invalid_plan"
          return PlanView.new(next_action: pending.action, next_issue: pending.issue,
            ready: [], excluded: in_flight_excluded(pending) + lease_excluded(routing.leases),
            leases: routing.leases, invalid_reason: pending.reason, milestone: pending.milestone)
        end

        milestones = routing.milestones
        state, milestone = Milestones.active(milestones, open_issue_counts: open_counts(snapshot, milestones),
          work_issue_counts: work_counts(snapshot, milestones))
        case state
        when :idle
          return PlanView.new(next_action: pending&.action || "idle", next_issue: pending&.issue,
            ready: [], excluded: pending ? combined_excluded(pending, routing.leases, []) : [],
            invalid_reason: nil, milestone: nil, leases: routing.leases)
        when :handoff_release
          return PlanView.new(next_action: pending&.action || "handoff_release", next_issue: pending&.issue,
            ready: [], excluded: pending ? combined_excluded(pending, routing.leases, []) : [],
            invalid_reason: nil, milestone: milestone&.number, leases: routing.leases)
        end

        if pending && !Routing.capacity_available?(snapshot, record, records)
          return PlanView.new(next_action: pending.action, next_issue: pending.issue, ready: [],
            excluded: combined_excluded(pending, routing.leases, []),
            invalid_reason: nil, milestone: pending.milestone, leases: routing.leases)
        end

        active_leases = Scope.leases_of(snapshot.in_progress_issues)
        main = evaluate_milestone(milestone, snapshot, "active 主线", active_leases: active_leases,
          coordinator_login: login_for(snapshot, coordinator_id))
        if main.invalid_reason
          return PlanView.new(next_action: "invalid_plan", next_issue: nil, ready: [],
            excluded: pending ? combined_excluded(pending, routing.leases, []) : [],
            invalid_reason: main.invalid_reason, milestone: milestone&.number, leases: routing.leases)
        end

        unless main.ready.empty?
          return PlanView.new(next_action: "claim_issue", next_issue: main.ready.first.number,
            ready: main.ready, excluded: main.excluded, invalid_reason: nil,
            milestone: milestone&.number, leases: routing.leases) if pending.nil?

          return PlanView.new(next_action: pending.action, next_issue: pending.issue,
            ready: main.ready, excluded: combined_excluded(pending, routing.leases, main.excluded),
            invalid_reason: nil, milestone: pending.milestone || milestone&.number,
            leases: routing.leases)
        end

        # 主线 blocked（或已有在途动作抢占 next_action）时，并行轨按序补位
        # （与 select_parallel 逐分支一致；invalid_plan 不换轨掩盖，全部 blocked
        # 时维持 main 的 excluded）。
        excluded = main.excluded
        parallel = parallel_outcome(milestones, snapshot, active_leases, coordinator_id)
        if parallel&.invalid_reason
          return PlanView.new(next_action: "invalid_plan", next_issue: nil, ready: [],
            excluded: pending ? combined_excluded(pending, routing.leases, excluded) : excluded,
            invalid_reason: parallel.invalid_reason, milestone: parallel.milestone,
            leases: routing.leases)
        end

        if pending
          ready = []
          candidate_milestone = pending.milestone || milestone&.number
          if parallel && !parallel.ready.empty?
            ready = parallel.ready
            excluded = parallel.excluded
            candidate_milestone = pending.milestone || parallel.milestone
          end
          return PlanView.new(next_action: pending.action, next_issue: pending.issue,
            ready: ready, excluded: combined_excluded(pending, routing.leases, excluded),
            invalid_reason: nil, milestone: candidate_milestone, leases: routing.leases)
        end

        unless parallel.nil? || parallel.ready.empty?
          return PlanView.new(next_action: "claim_issue", next_issue: parallel.ready.first.number,
            ready: parallel.ready, excluded: parallel.excluded, invalid_reason: nil,
            milestone: parallel.milestone, leases: routing.leases)
        end

        PlanView.new(next_action: "blocked", next_issue: nil, ready: [], excluded: excluded,
          invalid_reason: nil, milestone: milestone&.number, leases: routing.leases)
      end

      # 并行轨按序找第一条可执行的轨；invalid_plan 立即返回（不换轨掩盖），
      # 全部 blocked 返回 nil 由调用方维持 main 的结论。
      def parallel_outcome(milestones, snapshot, active_leases, coordinator_id)
        Milestones.parallel_tracks(milestones, open_issue_counts: open_counts(snapshot, milestones),
            work_issue_counts: work_counts(snapshot, milestones)).each do |track|
          outcome = evaluate_milestone(track, snapshot, "并行轨", active_leases: active_leases,
            coordinator_login: login_for(snapshot, coordinator_id))
          return outcome if outcome.invalid_reason || !outcome.ready.empty?
        end
        nil
      end

      # 在途动作行 + 租约表 + milestone 排除集合并成 plan 的 excluded 行。
      # 在途卡以动作/租约表为准（同一 issue 的 milestone 排除行不重复列出），
      # 同一 issue+code 只保留一行。
      def combined_excluded(action, leases, milestone_rows)
        rows = (in_flight_excluded(action) + lease_excluded(leases)).uniq do |row|
          [row["issue"], row["code"]]
        end
        seen = rows.map { |row| row["issue"] }.compact.to_set
        rows + milestone_rows.reject { |row| seen.include?(row["issue"]) }
      end

      # leases：逐租约动作表（§4.1），plan 输出据此展示每张在途卡的下一步。
      PlanView = Data.define(:next_action, :next_issue, :ready, :excluded, :invalid_reason,
        :milestone, :leases)

      # 在途动作 → plan 的 excluded 行（枚举码口径见 quickstart plan 条目）。
      def in_flight_excluded(action)
        code = case action.action
               when "needs_human" then "needs_human"
               when "resume_pr", "resume_issue", "wait" then "already_in_progress"
               end
        return [] unless code && action.issue

        [{"issue" => action.issue, "reason" => action.reason, "code" => code}]
      end

      # 在途租约的动作 → plan 的 excluded 行。与 in_flight_excluded 的区别：
      # 这里覆盖**全部**在途卡（多租约），wait 也列出，便于观察容量占用。
      def lease_excluded(leases)
        Array(leases).map do |lease|
          code = case lease.action
                 when "invalid_plan" then "invalid_plan"
                 when "needs_human" then "needs_human"
                 when "wait" then "waiting"
                 else "already_in_progress"
                 end
          {"issue" => lease.issue, "reason" => lease.reason, "code" => code}
        end
      end

      # ---- 在并行轨上按序号找第一条能选出卡的轨 ----

      # 都无就绪卡则返回 nil，交给调用方决定。
      # blocked 可以继续试下一轨（只是这条轨暂无可做卡），
      # 但 invalid_plan 是配置错误，必须立即上报——跳过它会掩盖非法依赖图。
      def select_parallel(snapshot, milestones, observed, active_leases: [], coordinator_id: nil)
        Milestones.parallel_tracks(milestones, open_issue_counts: open_counts(snapshot, milestones),
            work_issue_counts: work_counts(snapshot, milestones)).each do |track|
          outcome = milestone_action(
            evaluate_milestone(track, snapshot, "并行轨", active_leases: active_leases,
              coordinator_login: login_for(snapshot, coordinator_id)), observed)
          return outcome unless outcome.action == "blocked"
        end

        nil
      end

      # 以实际 open 卡计数，避免 milestone.open_issues 缓存滞后导致误判收口。
      # 若快照只覆盖部分 milestone（离线快照常见），回退到缓存字段。
      def open_counts(snapshot, milestones)
        counts = snapshot.issues.select(&:open?).group_by(&:milestone).transform_values(&:length)
        milestones.to_h do |item|
          [item.number, counts.fetch(item.number, item.open_issues)]
        end
      end

      # 只数「工作卡」：proposal 与 kind=tracking/manual/design 留在 milestone 里
      # 不该让 active 主线继续占位（implementer-loop §2.1 的「工作卡已清」）。
      # 缺 Automation 的工作卡仍然计数——元数据缺口要修，不能靠不计它蒙混过去。
      # 快照未覆盖该 milestone 时退回 open 卡计数（缓存字段分不出卡种）。
      def work_counts(snapshot, milestones)
        covered = snapshot.issues.select(&:open?).group_by(&:milestone)
        fallback = open_counts(snapshot, milestones)
        milestones.to_h do |item|
          rows = covered[item.number]
          count = rows ? rows.count { |issue| work_card?(issue) } : fallback.fetch(item.number, 0)
          [item.number, count]
        end
      end

      # 工作卡 = 不是 proposal、且 kind 不是 non-work（tracking/manual/design）。
      # 与 exclusion_reason 的排除口径同源，避免「排除它却不认它已被排除」。
      def work_card?(issue)
        return false if issue.proposal?

        kinds = issue.kind_labels
        return false if kinds.length == 1 && NON_WORK_KINDS.include?(kinds.first.delete_prefix(Model::KIND_LABEL_PREFIX))

        true
      end

      # ---- milestone 评估（select_action 与 plan 的单一事实源）----

      # 返回 MilestoneOutcome：ready 按计划顺序升序；excluded 条目带枚举码；
      # invalid_reason 非空表示依赖图/候选证据非法（覆盖一切就绪语义）。
      # coordinator_id → github_login；显式 id 无映射即 nil——调用方按
      # 无分区处理（离线夹具保持旧语义）；映射错误由 CLI 侧 fail-closed。
      def login_for(snapshot, coordinator_id)
        snapshot.login_for(coordinator_id)
      end

      def evaluate_milestone(milestone, snapshot, label, active_leases: [], coordinator_login: nil)
        excluded = []
        candidates = []
        # 已被任意 open PR 关联的卡不得再认领（§3.3 第 2 步）。
        pr_issue_numbers = snapshot.pull_requests.select(&:open?).flat_map(&:closing_issues).to_set

        snapshot.issues.select { |issue| issue.open? && issue.milestone == milestone.number }.each do |issue|
          if pr_issue_numbers.include?(issue.number)
            excluded << {"issue" => issue.number, "reason" => "已有 open PR 关联，禁止重复开工",
                         "code" => "has_pr"}
            next
          end

          # assignee 工作分区（#333）：只作候选过滤，不作认领锁——认领所有权
          # 仍由租约凭据承担。assignee 为空任何人可做；非空且不含我的
          # github_login 则排除（coordinator_login 为 nil 时不过滤，离线旧语义）。
          if coordinator_login && !issue.assignees.empty? && !issue.assignees.include?(coordinator_login)
            excluded << {"issue" => issue.number,
                         "reason" => "assignee 分区给 #{issue.assignees.join("、")}，非本 coordinator（#{coordinator_login}）",
                         "code" => "assignee_partition"}
            next
          end

          text, code = exclusion_reason(issue)
          if text
            excluded << {"issue" => issue.number, "reason" => text, "code" => code}
            next
          end

          begin
            automation = Dependencies.automation_for(issue)
          rescue InvalidPlan => e
            excluded << {"issue" => issue.number, "reason" => e.message, "code" => "invalid_plan"}
            next
          end

          if automation.nil?
            excluded << {"issue" => issue.number, "reason" => "缺 Automation 块，元数据未补齐",
                         "code" => "missing_automation"}
            next
          end
          if issue.kind_labels.length > 1
            excluded << {"issue" => issue.number,
                         "reason" => "kind label 必须恰一个：#{issue.kind_labels.sort.inspect}",
                         "code" => "invalid_plan"}
            next
          end
          kind = issue.kind
          if NON_WORK_KINDS.include?(kind)
            excluded << {"issue" => issue.number, "reason" => "kind=#{kind}",
                         "code" => "non_work_kind"}
            next
          end

          candidates << issue.with(automation: automation)
        end

        problem_rows = Dependencies.validate_graph(candidates, snapshot)
        unless problem_rows.empty?
          detail = problem_rows.map { |number, message| "##{number} #{message}" }.join("；")
          return MilestoneOutcome.new(milestone: milestone.number, label: label, ready: [], excluded: excluded,
            metadata_gaps: metadata_gaps(milestone, snapshot), candidate_count: candidates.length,
            blocked_reason: nil, invalid_reason: "依赖图非法：#{detail}")
        end

        evaluated = candidates.map { |issue| [issue, Dependencies.evaluate(issue, snapshot)] }
        invalid = evaluated.select { |_issue, result| result.invalid? }
        unless invalid.empty?
          detail = invalid.map { |issue, result| "##{issue.number} #{result.reasons.join("；")}" }.join("；")
          return MilestoneOutcome.new(milestone: milestone.number, label: label, ready: [], excluded: excluded,
            metadata_gaps: metadata_gaps(milestone, snapshot), candidate_count: candidates.length,
            blocked_reason: nil, invalid_reason: "候选证据非法：#{detail}")
        end

        excluded.concat(
          evaluated.reject { |_issue, result| result.ready? }.map do |issue, result|
            {"issue" => issue.number, "reason" => result.reasons.join("；"), "code" => "depends_on_unmet"}
          end
        )

        ready = evaluated.select { |_issue, result| result.ready? }.map(&:first)
        ready.sort_by! { |issue| issue.automation["order"] }
        # scope 冲突预算（§6.1 / Q4=A）：与在途租约重叠或声明缺失的候选不进就绪集。
        # 容量 1 且无在途租约时此过滤恒为空集，行为与单卡一致。
        ready, scope_excluded = Scope.filter_candidates(ready, active_leases)
        scope_excluded.each do |row|
          excluded << {"issue" => row[:issue], "reason" => row[:reason], "code" => "scope_conflict"}
        end
        blocked_reason = if ready.empty?
          if candidates.empty?
            "#{label}内无可执行工作包（元数据未补齐）"
          elsif scope_excluded.any? && scope_excluded.length == evaluated.count { |_i, r| r.ready? }
            scope_blocked_reason(label, scope_excluded)
          else
            "#{label}内候选均被前置阻塞"
          end
        end
        MilestoneOutcome.new(milestone: milestone.number, label: label, ready: ready, excluded: excluded,
          metadata_gaps: metadata_gaps(milestone, snapshot), candidate_count: candidates.length,
          blocked_reason: blocked_reason, invalid_reason: nil)
      end

      # 全量就绪卡被 scope 预算挡下时的结论文本（#509）：缺 scope 与真重叠分开
      # 说清。旧文本一律「均与在途租约 scope 冲突」，让「这批卡只是没写 scope」
      # 看起来像「真的撞车」，于是没人知道该去补什么。
      def scope_blocked_reason(label, scope_excluded)
        missing = scope_excluded.select { |row| row[:scope].nil? }
        if missing.empty?
          return "#{label}内就绪卡均与在途租约 scope 冲突"
        end
        if missing.length < scope_excluded.length
          return "#{label}内就绪卡均被 scope 预算挡下" \
            "（缺 scope #{missing.length} 张、与在途重叠 #{scope_excluded.length - missing.length} 张）"
        end

        hints = missing.flat_map { |row| Array(row[:suggestion]) }.uniq
        text = "#{label}内就绪卡都缺 scope，无法与在途租约比较；本轮不认领"
        return text if hints.empty?

        "#{text}；建议补 scope（照抄各卡正文里的真实改动面）：#{hints.map { |path| "`#{path}`" }.join("、")}"
      end

      # MilestoneOutcome → next 的单一动作（excluded 剥掉 code，保持 §4 契约形状）。
      def milestone_action(outcome, observed)
        excluded = outcome.excluded.map { |entry| {"issue" => entry["issue"], "reason" => entry["reason"]} }
        if outcome.invalid_reason
          return invalid(observed, outcome.invalid_reason)
        end
        if outcome.ready.empty?
          return action("blocked", observed, outcome.blocked_reason,
            milestone: outcome.milestone, excluded: excluded,
            metadata_gaps: outcome.metadata_gaps)
        end

        chosen = outcome.ready.first
        action("claim_issue", observed, "#{outcome.label}内无前置阻塞的可执行工作包中计划顺序最小",
          milestone: outcome.milestone, issue: chosen.number, excluded: excluded)
      end

      # 隐形卡：看起来是工作包，但元数据不全导致选择器无从调度。
      # 两类都要列出，否则 Maintainer 只知道「有缺口」却不知道是哪几张：
      #   1. 挂了 active milestone，但缺 Automation 块 —— 只会进 excluded，
      #      而 excluded 的 reason 混在大量「前置阻塞」里，难以眼检。
      #   2. 没挂任何 milestone —— 连 excluded 都进不去，完全隐形。
      def metadata_gaps(milestone, snapshot)
        snapshot.issues.select { |issue| issue.open? }.filter_map do |issue|
          next unless work_package_like?(issue)
          # 独立小修无 milestone 是正常形态，不算缺口——它走人工认领，不进自动选卡。
          next if issue.small_fix?

          missing = []
          if issue.milestone.nil?
            missing << "milestone"
          elsif issue.milestone != milestone.number
            # 属于别的 milestone 或并行轨：不归本 active 主线调度，不算缺口。
            next
          end
          missing << "automation" if issue.automation.nil?
          next if missing.empty?

          {"issue" => issue.number, "missing" => missing}
        end
      end

      # 「看起来是工作包」的判据（#331 起单一判据）：
      # 有 Automation 块且不是 non-work kind label。正文依赖节启发式已随
      # 单源化删除——正文里的 #N 不再参与任何调度判定（正文不可影响调度）。
      # plan 标签已废弃：排期只看 milestone，未排期的工作包本来就不该出现在缺口清单里。
      def work_package_like?(issue)
        # design / tracking / manual 明确不归 Implementer，不能进缺口提示。
        kinds = issue.kind_labels
        return false if kinds.length == 1 && NON_WORK_KINDS.include?(kinds.first.delete_prefix(Model::KIND_LABEL_PREFIX))

        !issue.automation.nil?
      end

      # 返回 [原因文本, 枚举码]：文本与 next 的 excluded 逐字一致；
      # 码供 plan 输出（needs_human/metadata_invalid/proposal/already_in_progress）。
      def exclusion_reason(issue)
        return ["#{Model::HUMAN_LABEL} 等待人工", "needs_human"] if issue.label?(Model::HUMAN_LABEL)
        return [Model::INVALID_LABEL, "metadata_invalid"] if issue.label?(Model::INVALID_LABEL)
        # 与 in_progress_issues 同口径：Proposal 不是 Implementer 的工作对象，
        # 即使带合法 work_package Automation 块也不得进入候选。
        return ["proposal 不进入 Implementer 选卡", "proposal"] if issue.proposal?
        return ["status=#{issue.status} 已认领", "already_in_progress"] if issue.working?

        nil
      end

      # 动作构造器与路由同源（Routing 是 action/invalid 的唯一定义处）。
      def action(name, observed, reason, **rest)
        Routing.action(name, observed, reason, **rest)
      end

      def invalid(observed, reason)
        Routing.invalid(observed, reason)
      end
    end
  end
end
