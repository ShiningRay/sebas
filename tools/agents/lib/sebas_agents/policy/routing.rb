# frozen_string_literal: true

module SebasAgents
  module Policy
    # 路由与逐租约动作（M4x-Parallel-WP3，#221；Proposal §3.2、§4.1）。
    #
    # 从 Policy::Selection 拆出：路由负责「现在该做什么」（在途优先，逐卡求值），
    # Selection 负责「没有在途工作时选哪张新卡」。两块共用 action/invalid 构造器，
    # 由本模块提供，Selection 转调。
    module Routing
      extend self

      # 在途状态优先于 milestone 评估（§3.2）；逐租约求值见 §4.1。
      Routing = Data.define(:observed, :milestones, :action, :leases)

      # 单张在途租约的动作（Proposal §4.1）。`owned` 表示本 coordinator 持有该租约的
      # 本地记录；非本机持有只参与「占容量」判定，不产生续做动作（F6 不接管）。
      LeaseAction = Data.define(:issue, :action, :reason, :pr, :owned) do
        def initialize(issue:, action:, reason:, pr: nil, owned: false)
          super
        end

        def to_h
          {
            "issue" => issue,
            "action" => action,
            "reason" => reason,
            "pr" => pr,
            "owned" => owned
          }.compact
        end

        # wait 不占算力（§7.1）：coordinator 可转去处理别的租约或补位。
        def waiting? = action == "wait"
      end

      # 越小越先执行：合并就绪排最前（main 每前进一次就 BEHIND，越晚越贵）；
      # needs_human 排最后，它等的是人。
      ACTION_PRIORITY = {
        "merge_ready" => 0,
        "resume_pr" => 1,
        "resume_issue" => 2,
        "needs_human" => 3
      }.freeze

      # 返回 Routing：action 非 nil 表示命中在途/冲突分支，调用方直接采用，
      # 不再评估 milestone；action 为 nil 表示还有容量可以选新卡。
      # leases 为全部在途卡的动作表。
      #
      # `record` 兼容旧的单条本地记录，`records` 承载 per-issue 多租约。
      def routing(snapshot, record, records: [], now: Time.now.utc)
        milestones = Milestones.normalize(snapshot.milestones)
        observed = snapshot.main_sha
        owned_records = normalize_records(record, records)
        in_progress = snapshot.in_progress_issues


        # F15 先于 settled 判定：merging 记录即使 PR 已合并也要走自己的对账
        # （要抓目标分支被改写、PR 关闭未合并这两种），否则会被 settled 静默吞掉。
        # 记录停在 merging 说明 coordinator 在合并步骤中途崩溃：
        # - PR 已合并：目标分支不是 main → 人工；否则 main 必需检查确认后 unclaim（#326）
        # - PR 仍 open：从归属校验与 --pre 重来（不沿用崩溃前的核验结论）
        # 逐条对账：只取第一条会漏掉后面的 merging 记录（多租约并行下常见）。
        # 首个能判定的结果立即返回；nil 表示该记录尚不自洽，交给下一条。
        owned_records.select { |data| data["phase"] == "merging" }.each do |merging|
          resume = MergingReconcile.call(merging, snapshot, observed,
            ->(name, obs, reason, issue:) { action(name, obs, reason, issue: issue) })
          next unless resume

          return Routing.new(observed: observed, milestones: milestones, leases: [],
            action: resume)
        end

        # 已合并待释放：PR 已合并、或卡已以 completed 关闭，但本地记录还没走到
        # released。这是「合并 → unclaim」之间的正常状态，不是所有权冲突——
        # 判成 orphan 会让另一张在途卡（B）连带 invalid_plan。
        settled = owned_records.select { |data| settled_record?(data, snapshot) }
        owned_records -= settled

        # 容量（recovery §5 / Q3；#333 起按 coordinator 分桶）：容量只约束本
        # coordinator 的**活动**在途卡（settled 已剔除，#344 review——
        # 已合并待释放的记录不占配额，也不触发容量 wait）。其他 coordinator
        # 的合法在途卡不占我的容量、也不再构成 invalid_plan。
        my_issues = in_progress.select do |issue|
          owned_records.any? { |data| data["issue"].to_i == issue.number }
        end

        # 本地记录与远端冲突：只在远端**确实有**认领时判。远端无认领说明
        # 卡被释放或从未确认，那是 aborted 与续做分支的事，不是所有权冲突。
        orphan = owned_records.find do |data|
          data["issue"].to_i.positive? &&
            !in_progress.empty? &&
            in_progress.none? { |item| item.number == data["issue"].to_i }
        end
        if orphan
          return Routing.new(observed: observed, milestones: milestones, leases: [],
            action: invalid(observed, "本地记录 issue ##{orphan["issue"]} 与远端认领 #{in_progress.map(&:number).join("、")} 冲突"))
        end

        # aborted 表示认领未被确认：必须在任何恢复分支之前对账。
        aborted = owned_records.find { |data| data["phase"] == "aborted" }
        if aborted
          target = snapshot.issue(aborted["issue"].to_i)
          return Routing.new(observed: observed, milestones: milestones, leases: [],
            action: reconcile_aborted(target, aborted, observed))
        end

        # 未认领的暂停卡带 agent:resume → 允许恢复认领（§3.2）。这一步先于
        # 在途租约逐卡求值：暂停恢复的目标可能还没被认领回来。
        pending_resume = snapshot.issues.find do |issue|
          issue.open? && issue.label?(Model::HUMAN_LABEL) && issue.label?(Model::RESUME_LABEL) &&
            in_progress.none? { |item| item.number == issue.number }
        end
        if pending_resume
          return Routing.new(observed: observed, milestones: milestones, leases: [],
            action: resume_paused(pending_resume, nil, observed))
        end

        # 逐租约求值（§4.1）：每张在途卡一个动作，互不阻塞。
        leases = in_progress.map do |issue|
          data = owned_records.find { |item| item["issue"].to_i == issue.number }
          lease_action(issue, snapshot, observed, owned: !data.nil?, record: data, now: now)
        end

        # 任一租约 invalid → 整体拒绝：不确定的所有权不能被其他租约的进度掩盖。
        broken = leases.find { |lease| lease.action == "invalid_plan" }
        if broken
          return Routing.new(observed: observed, milestones: milestones, leases: leases,
            action: invalid(observed, broken.reason))
        end

        # 本机持有的租约优先：先推进它（含 merge_ready 与 needs_human）。
        mine = leases.select(&:owned)
        actionable = mine.reject(&:waiting?)
        unless actionable.empty?
          chosen = actionable.min_by { |lease| ACTION_PRIORITY.fetch(lease.action, 99) }
          target = snapshot.issue(chosen.issue)
          return Routing.new(observed: observed, milestones: milestones, leases: leases,
            action: action(chosen.action, observed, chosen.reason,
              issue: chosen.issue, milestone: target&.milestone))
        end

        # 本 coordinator 配额已满 → wait（#333：超额是排队不是配置错误；
        # 其他 coordinator 的在途卡不占我的配额，不触发此分支）。
        if my_issues.length >= snapshot.capacity
          owned_lease = leases.select(&:owned).min_by { |lease| ACTION_PRIORITY.fetch(lease.action, 99) }
          waiting = owned_lease ||
            leases.first ||
            LeaseAction.new(issue: my_issues.first.number, action: "wait", reason: "本 coordinator 在途 #{my_issues.map(&:number).join("、")} 已达容量 #{snapshot.capacity}，等待其收口", owned: true)
          return Routing.new(observed: observed, milestones: milestones, leases: leases,
            action: action("wait", observed, waiting.reason, issue: waiting.issue))
        end

        # 有已合并待释放的记录、且没有别的在途卡可推进：先收口（释放租约），
        # 否则记录会一直挂着，下一轮仍要重新判断。
        unless settled.empty?
          pending = settled.first
          return Routing.new(observed: observed, milestones: milestones, leases: leases,
            action: action("release_ready", observed,
              "## #{pending["issue"]} 的 PR 已合并，main 必需检查确认后跑 unclaim 释放租约（#326）",
              issue: pending["issue"].to_i))
        end

        # 容量还有空位（含「本机一张在等、容量 2」）：落到 milestone 评估补位（§7.1）。
        Routing.new(observed: observed, milestones: milestones, leases: leases, action: nil)
      end

      # 记录已进入「等释放」态：PR 已合并，或卡已以 completed 关闭。
      # 两种都说明工作已完成，只是还没 unclaim；不该因此拖累其他租约。
      def settled_record?(data, snapshot)
        issue = snapshot.issue(data["issue"].to_i)
        return true if issue&.completed?

        pr_number = data["pr"].to_i
        return false unless pr_number.positive?

        pr = snapshot.pull_request(pr_number)
        pr&.merged? || false
      end

      # 合并 record（单条，兼容）与 records（多条），并剥掉已释放的。
      # released 表示该卡已收口，只剩历史价值：继续当活动记录会报假冲突、
      # 或把它的 worktree 当续做依据（两个都是把 next 堵死的老 bug）。
      def normalize_records(record, records)
        list = Array(records).compact
        list += [record] if record
        list.reject { |data| data.nil? || data.empty? }
          .reject { |data| data["phase"].to_s == "released" }
          .uniq { |data| data["issue"].to_i }
      end

      # 本 coordinator 是否还有空余容量可认领新卡。口径与 routing 的容量判定
      # 同源：只数本地持有的活动在途记录；已合并待释放（settled）的记录不占
      # 配额（#344）。plan 在已有在途动作时据此决定是否继续给出新卡候选。
      def capacity_available?(snapshot, record, records)
        owned = normalize_records(record, records)
        owned -= owned.select { |data| settled_record?(data, snapshot) }
        in_progress = snapshot.in_progress_issues
        used = in_progress.count do |issue|
          owned.any? { |data| data["issue"].to_i == issue.number }
        end
        used < snapshot.capacity
      end

      # 单张在途租约的动作（§4.1）。归属校验排在一切动作之前：PR 不是本租约的
      # PR、目标分支不是 main、一个 PR 关联多卡，一律 invalid_plan，不看检查是否全绿。
      def lease_action(issue, snapshot, observed, owned:, record: nil, now: Time.now.utc)
        number = issue.number
        pr = snapshot.pull_requests.select(&:open?).find { |item| item.closing_issues.include?(number) }

        if pr
          if pr.closing_issues.length > 1
            return LeaseAction.new(issue: number, action: "invalid_plan", pr: pr.number, owned: owned,
              reason: "PR ##{pr.number} 关联了 #{pr.closing_issues.length} 张卡（#{pr.closing_issues.join("、")}），一个 PR 只允许关联一张卡")
          end
          # base 必须明确是 main（§7.2 三次核对里的第一处）。
          # 缺失/空串不构成「未取到故放行」的理由：目标分支是安全边界，宁可
          # 停下来补取。这与 files 缺失按不可判定处理同一口径。
          unless pr.base == "main"
            return LeaseAction.new(issue: number, action: "invalid_plan", pr: pr.number, owned: owned,
              reason: "PR ##{pr.number} 的目标分支是 #{pr.base.inspect}（只允许 main；缺失即不可判定）")
          end
          expected = record && record["branch"].to_s
          if expected && !expected.empty? && pr.branch != expected
            return LeaseAction.new(issue: number, action: "invalid_plan", pr: pr.number, owned: owned,
              reason: "PR ##{pr.number} 的分支 #{pr.branch.inspect} 与租约分支 #{expected.inspect} 不一致")
          end
        end

        if issue.label?(Model::HUMAN_LABEL) && issue.label?(Model::RESUME_LABEL)
          return LeaseAction.new(issue: number, action: "resume_issue", pr: pr&.number, owned: owned,
            reason: "暂停卡 ##{number} 已获 #{Model::RESUME_LABEL}；核验 Maintainer 解决说明后移除暂停标签并恢复原归属")
        end

        # needs:human 只作用于本卡（Q9 默认值）：不再阻塞其他租约。
        if issue.label?(Model::HUMAN_LABEL)
          return LeaseAction.new(issue: number, action: "needs_human", pr: pr&.number, owned: owned,
            reason: "## #{number} 处于 #{Model::HUMAN_LABEL}，等待 Maintainer 解除暂停（只影响本卡）")
        end

        if pr
          # 越界检测（§6 / F14）：PR 变更文件必须落在租约 scope 内。scope 是
          # 调度预算，靠事后检测兜底——越界即停本卡，不继续推进合并。
          #
          # 无条件调用：files 为 nil（快照未取）时 Scope.violations 也会返回
          # 「无法判定」，这里照样转 needs_human。理由与 §6.2 一致：安全边界不押在
          # 「没取到就等于没违规」上。代价是快照缺 files 的在途 PR 会停下来——
          # 这是有意的，让 coordinator 去补取，而不是默默放行。
          lease_scope = Policy::Scope.lease_of(issue)[:scope]
          violation = Policy::Scope.violations(Policy::Scope.without_shared_process_paths(pr.files), lease_scope)
          if violation
            return LeaseAction.new(issue: number, action: "needs_human", pr: pr.number,
              owned: owned, reason: "##{number} 越界（#{violation}）：本租约暂停，等 Maintainer 裁决")
          end

          classified = classify_pr(pr, issue, observed)
          return LeaseAction.new(issue: number, action: classified.action, pr: pr.number,
            owned: owned, reason: classified.reason)
        end

        # owned 为 true 却没有记录：调用方把「有记录」与「记录内容」传岔了，
        # 按 fail-closed 拒绝（正常路径下 owned 与 record 同源）。
        return LeaseAction.new(issue: number, action: "invalid_plan", owned: owned,
          reason: "##{number} 已认领但缺本地运行记录") if owned && (record.nil? || record.empty?)

        if record && record["phase"] == "claiming"
          return LeaseAction.new(issue: number, action: "resume_issue", owned: owned,
            reason: "认领中断：本地记录为 claiming 且远端已标执行中，回读补全为 claimed")
        end

        # F5：worker 还活着就不能派第二个 worker 做同一张卡。这是 F5 真正要防的
        # 事故——双开两个 worker 写同一分支，比「晚一点续做」贵得多。
        state, detail = Worker.state(record, now: now)
        if state == :alive
          return LeaseAction.new(issue: number, action: "wait", owned: owned,
            reason: "worker 仍在运行（#{detail}）：不接管，等它自己推进或退出")
        end
        if state == :foreign
          # F6：别的机器的租约不归本 coordinator。这里不能给 resume_issue——
          # 那等于让本机去改别人正在做的分支。
          return LeaseAction.new(issue: number, action: "wait", owned: owned,
            reason: "非本机租约（#{detail}）：不接管，占容量等对方 coordinator 收口")
        end
        # :unknown 也不能续做：F5 契约只允许「心跳过期 **且** 同机 pid 不存活」
        # 才恢复。缺 pid 或旧记录没有心跳字段都不满足该条件——没有「原 worker
        # 已停」的证据就派工，会让两个 worker 同时写同一分支。
        # 旧记录的处理另设一条出路：先跑一次 `heartbeat --apply --pid <pid>`
        # 补上字段，之后就能按双证据判定。
        if state == :unknown
          return LeaseAction.new(issue: number, action: "wait", owned: owned,
            reason: "worker 状态不可判定（#{detail}）：不自动接管。" \
              "确认原 worker 已停后，用 resume <issue> --apply 显式续跑；" \
              "worker 仍在跑则让它先 heartbeat --apply --pid <pid> 补上证据")
        end

        # 到这里只剩 :gone：心跳过期且本机 pid 已不存在，可以沿用原 worktree 续做。
        LeaseAction.new(issue: number, action: "resume_issue", owned: owned,
          reason: "worker 已失联（#{detail}）：沿用原 worktree 续做")
      end

      # 找本 Implementer 的在途 PR：优先本地记录，其次「任一认领/记录关联」，再退到
      # 「PR 关联了未认领但属于本仓 open 卡」——后者用于发现重复开工风险。
      def own_pull_request(snapshot, record, claimed)
        if record && record["pr"]
          pr = snapshot.pull_request(record["pr"].to_i)
          return pr if pr&.open?
        end

        candidates = snapshot.pull_requests.select(&:open?)
        if claimed
          found = candidates.find { |pr| pr.closing_issues.include?(claimed.number) }
          return found if found
        end

        record_issue = record && record["issue"].to_i
        return candidates.find { |pr| pr.closing_issues.include?(record_issue) } if record_issue&.positive?

        nil
      end

      def classify_pr(pr, issue, observed)
        number = issue.number
        if pr.failing_checks.any?
          names = pr.failing_checks.map { |check| check["name"] }.compact.join("、")
          return action("resume_pr", observed, "在途 PR ##{pr.number} 有失败检查：#{names}", issue: number)
        end
        if pr.unresolved_threads.any?
          return action("resume_pr", observed,
            "在途 PR ##{pr.number} 有 #{pr.unresolved_threads.length} 条未解决 review thread", issue: number)
        end
        # BEHIND 必须由队列的 update_branch 步骤处理（§3）。若在这里返回
        # resume_pr，`MergeQueue.plan`（只收 merge_ready）就永远看不到这张 PR，
        # update 步骤成了死代码——上一轮正是这么断的。
        if pr.merge_state_status == "BEHIND"
          return action("merge_ready", observed,
            "在途 PR ##{pr.number} BEHIND：进队列由 update_branch 同步 main 后重核验",
            issue: number)
        end
        if pr.pending_checks.any?
          return action("wait", observed, "在途 PR ##{pr.number} 等待 CI", issue: number)
        end
        if pr.merge_state_status == "CLEAN" || pr.merge_state_status == "UNSTABLE"
          # UNSTABLE 可来自非必检 CodeRabbit；队列仍会逐项验证必检清单（当前四项），
          # 且其他确定性检查失败/未完成不会通过。真正放行仍需 --pre 与独立核验。
          return action("merge_ready", observed,
            "在途 PR ##{pr.number} 为 #{pr.merge_state_status} 且 thread 清零，进入合并队列核对真实必检（仍需 verify merge --pre 与独立核验）",
            issue: number)
        end

        action("wait", observed, "在途 PR ##{pr.number} 状态 #{pr.merge_state_status.inspect}，等待事件", issue: number)
      end

      # 同时带 needs:human 与 agent:resume：先核验解决说明，再同一动作移除两标签。
      # aborted 必须显式对账，而不是直接续跑。
      # 远端有标签 → 需要人工确认这次写入属于本认领；
      # 远端无标签 → 结论是锁不存在，需重新认领。
      # target 可能为 nil（记录里的 issue 不在快照内），此时也要拒绝继续。
      def reconcile_aborted(target, record, observed)
        number = target&.number || record["issue"]
        written = record["status_written"]
        if written == true
          return action("invalid_plan", observed,
            "## #{number} 的认领处于 aborted 且可能已写 status（status_written=true）：" \
            "需 Maintainer 核对远端 status 是否为 In progress，确认后清除记录再重新认领",
            issue: number, milestone: target&.milestone)
        end

        action("invalid_plan", observed,
          "## #{number} 的认领处于 aborted（status_written=#{written.inspect}）：" \
          "先删除本地运行记录，再用 claim 重新认领，不得直接续跑",
          issue: number, milestone: target&.milestone)
      end

      def resume_paused(issue, record, observed)
        action("resume_issue", observed,
          "暂停卡 ##{issue.number} 已获 agent:resume；核验 Maintainer 解决说明后移除暂停标签并恢复原归属",
          issue: issue.number, milestone: issue.milestone)
      end

      def resume_claimed(issue, record, observed)
        return invalid(observed, "##{issue.number} 已认领但缺本地运行记录") if record.nil? || record.empty?

        if record["issue"] && record["issue"].to_i != issue.number
          return invalid(observed, "本地记录 issue #{record["issue"].inspect} 与认领 ##{issue.number} 不符")
        end

        reason = if record["phase"] == "claiming"
          "认领中断：本地记录为 claiming 且远端标签已存在，回读补全为 claimed"
        else
          "续做已认领卡，沿用 worktree #{record["worktree"].inspect}"
        end
        action("resume_issue", observed, reason, issue: issue.number, milestone: issue.milestone)
      end

      # 动作构造器：唯一定义处（Selection 转调这里，保持两处形状一致）。
      # 此前本文件重复定义了两份，Ruby 用后者覆盖前者——行为一致但重复定义
      # 会让改一处漏一处，已合并。
      def action(name, observed, reason, milestone: nil, issue: nil, excluded: [], metadata_gaps: [])
        Model::Action.new(action: name, milestone: milestone, issue: issue,
          reason: reason, observed_main: observed, excluded: excluded,
          metadata_gaps: metadata_gaps)
      end

      def invalid(observed, reason)
        action("invalid_plan", observed, reason)
      end
    end
  end
end
