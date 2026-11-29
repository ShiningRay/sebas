# frozen_string_literal: true

require "json"

module SebasAgents
  # 合并队列（M4x-Parallel-WP3，#221；Proposal §7.2；#326 起串行点改为 main 必需检查）。
  #
  # 队列是**确定性规划层**：给定快照 + 本地记录，算出「下一个该处理哪张 PR、
  # 它卡在链上的哪一步」。执行仍由 coordinator 逐条跑命令完成，本模块不发任何写。
  #
  # 为什么串行单位是 main 必需检查（#326）：Evidence 升级曾是串行点，其退出后
  # 改为「上一张 merge commit 的 main 必需检查全绿」。main 侧每个并发组只有
  # 一个 pending 位，merge commit 的 CI 结论没落地就合下一张，会顶掉上一张
  # 的检查（cancel-in-progress 落空问题重演）。「合并—等 main 检查全绿—下一张」
  # 是唯一安全顺序。
  module MergeQueue
    # 链上步骤，按执行顺序。queue_step 返回其中一项。
    STEPS = %w[
      update_branch
      verify_pre
      changelog
      merge
      main_checks
      release
    ].freeze

    module_function

    # 规划入口。返回 QueuePlan：
    #   entries    —— 全部 merge_ready 候选，按进入顺序（issue 号升序稳定排序）
    #   head       —— 队首（nil 表示空队列）
    #   step       —— 队首卡在链上的下一步
    #   blocked_by —— 队首卡为何停下（人可读）
    QueuePlan = Data.define(:entries, :head, :step, :blocked_by) do
      def empty?
        head.nil?
      end

      def to_h
        {
          "entries" => entries.map(&:to_h),
          "head" => head,
          "step" => step,
          "blocked_by" => blocked_by
        }.compact
      end
    end

    QueueEntry = Data.define(:issue, :pr, :head_sha, :step, :blocked_by, :changelog_pending) do
      def to_h
        {
          "issue" => issue,
          "pr" => pr,
          "head_sha" => head_sha,
          "step" => step,
          "blocked_by" => blocked_by,
          "changelog_pending" => changelog_pending
        }.compact
      end
    end

    CHANGELOG_MARKER = "<!-- sebas-changelog -->"

    # Verifier 核验摘要评论的 marker（verify.yml verifier job 写入 PR 评论）。
    # 自动合并用它区分「终验通过」与「有条件通过」：两者的 CI check 都是绿
    # （有证据的未实测项不算打回），只有这张评论里的 unverified 计数能区分。
    VERIFIER_SUMMARY_MARKER = "<!-- verify-pr:summary -->"

    # 从 verifier 摘要评论正文解析核验计数。返回：
    #   {"blocker" => n, "must_fix" => n, "acceptable" => n, "unverified" => n}
    # 无 marker 返回 nil（正文不是摘要评论）；有 marker 但计数表残缺抛
    # InvalidPlan——结构坏了不能猜成 0 放行（口径同 changelog 的空块判定）。
    def verifier_summary_from_body(body)
      text = body.to_s
      return nil unless text.include?(VERIFIER_SUMMARY_MARKER)

      %w[blocker must_fix acceptable unverified].to_h do |level|
        match = text.match(/\|\s*#{level}\s*\|\s*(\d+)\s*\|/)
        raise InvalidPlan, "verifier 摘要评论缺 #{level} 计数，无法判定终验结论" unless match

        [level, Integer(match[1])]
      end
    end

    # 从 PR 正文抽出待追加条目（scribe.md §5 修订版：条目由 PR 携带）。
    # 返回 nil 表示没声明（旧路径：worker 自己写了 CHANGELOG）；返回 [] 表示
    # 声明了块但没有条目——那也算 pending，避免「空块 = 已完成」的静默放行。
    #
    # 取 marker 之后**第一个围栏块**的内容：不能按 ``` 简单 split，那样拿到
    # 的是围栏之前的那半截（实为空串），条目会被静默读成 0 条。
    def changelog_entries(body)
      text = body.to_s
      return nil unless text.include?(CHANGELOG_MARKER)

      rest = text[(text.index(CHANGELOG_MARKER) + CHANGELOG_MARKER.length)..].to_s
      open_at = rest.index("```")
      return [] unless open_at

      after_open = rest[(open_at + 3)..].to_s
      # 跳过围栏行剩余部分（可能带语言标记）到下一个换行
      after_open = after_open.sub(/\A[^\n]*\n/, "")
      close_at = after_open.index("```")
      block = close_at ? after_open[0...close_at] : after_open
      block.lines.map(&:strip).reject(&:empty?)
    end

    # 入口标识：条目必须自带 PR 引用，幂等与核验都按它判（Proposal §7.2）。
    # 两种写法都要求编号后是边界：`(#50)` / 行尾 / 非数字，否则
    # `/pull/501` 会被当成 `#50` 的条目，导致漏判。
    def entry_for?(line, pr_number)
      text = normalize_entry(line)
      text.match?(/\(##{pr_number}\)/) ||
        text.match?(%r{/pull/#{pr_number}(?!\d)})
    end

    # 条目归一化（#309）：PR 引用括号折算成半角 `(#N)` 并吞掉括号前空白
    # （`**（#50）` 与 `** (#50)` 是同一写法的两种排版），去首尾空白。
    # 实测存量两种括号宽度都有（#304 全角导致幂等失效），比对必须兼容两者。
    def normalize_entry(line)
      line.to_s.strip.gsub(/\s*[(（]#(\d+)[）)]/, '(#\1)')
    end

    # CHANGELOG 内容里是否已写入本 PR 的条目。
    def changelog_recorded?(content, pr_number)
      text = content.to_s
      return false if text.empty?

      text.lines.any? { |line| entry_for?(line, pr_number) }
    end

    CHANGELOG_PATH_SUFFIX = "CHANGELOG.md"

    # 从 PR 变更清单的 CHANGELOG.md patch 里取**新增行**（剥掉 `+` 前缀，
    # 跳过 `+++` 文件头）。核验只认 diff 增行：条目必须由本 PR 带进
    # CHANGELOG，main 上或本地文件里已有该行都不算数。没有 CHANGELOG.md
    # 变更返回 nil（与「有变更但零增行」区分开）。
    def changelog_added_lines(files)
      changelog = Array(files).find do |file|
        file.is_a?(Hash) &&
          [file["filename"], file[:path]].compact.any? { |path| path.to_s.end_with?(CHANGELOG_PATH_SUFFIX) }
      end
      return nil unless changelog

      changelog["patch"].to_s.lines.filter_map do |line|
        line.chomp.sub(/\A\+/, "") if line.start_with?("+") && !line.start_with?("+++")
      end
    end

    # CHANGELOG 核验（#309 方案 A）：PR 正文 marker 块声明的每条条目，
    # 都必须以 diff 增行的形式出现在本 PR 的 CHANGELOG.md 变更里——
    # 队列只读核验，缺了或对不上由 worker 补提交。数据形状不对一律
    # fail-closed（口径同 Scope.violations：未取回/非数组不等于没问题）。
    # 返回 [true, nil] 或 [false, 原因]。
    def verify_changelog(files, entries, pr_number)
      unless files.is_a?(Array)
        return [false, "PR 变更文件未取回或形状非法，无法核验 CHANGELOG 条目"]
      end

      added = changelog_added_lines(files)
      if added.nil?
        return [false, "PR 未携带 CHANGELOG.md 变更：声明的 #{Array(entries).length} 条条目不会随合并进入 main"]
      end

      referenced = added.any? { |line| entry_for?(line, pr_number) }
      missing = []
      inconsistent = []
      Array(entries).each do |entry|
        wanted = normalize_entry(entry)
        matched = added.any? { |line| entry_for?(line, pr_number) && normalize_entry(line) == wanted }
        next if matched

        # 有行引用了本 PR 但文本对不上 → 不一致；整段都没引用 → 缺失。
        # 两种都阻塞，但给 worker 的修复提示不同：改文本 vs 补变更。
        (referenced ? inconsistent : missing) << entry
      end
      unless missing.empty?
        return [false, "CHANGELOG 缺少 #{missing.length} 条已声明条目（diff 里没有对应增行）：#{missing.first(3).join('；')}"]
      end
      unless inconsistent.empty?
        return [false, "CHANGELOG 增行与 PR 正文声明不一致（引用了本 PR 但文本不同）：#{inconsistent.first(3).join('；')}"]
      end

      [true, nil]
    end

    # 验收背压（#221 §4 / Proposal §7.4）：队列要处理的 PR 数量。
    #
    # 口径不是「open PR 数」——那只反映有多少 PR 存在。这里只数租约动作为
    # `merge_ready` 的 PR：已进入合并队列、接下来要做核验 / update-branch /
    # 合并的。`wait`（等 CI）与 `needs_human` 还没到这一步，算进去会让背压
    # 虚高、掩盖真实排队。
    #
    # 注意 `merge_ready` **包含 BEHIND**：那类 PR 先要 `update_branch`，之后
    # 还得重核验，所以它确实占验收通道；只是它的第一步不是核验。
    #
    # 为什么单独给方法而不是在调用方写 `count`：`plan` 与 `queue` 两处都要，
    # 口径必须同源，否则「一个说 3 一个说 5」。
    def verifier_queue_depth(leases)
      Array(leases).count { |lease| lease.action == "merge_ready" && lease.pr }
    end

    # 规划合并队列。
    #
    # leases 为逐租约动作表（Policy::Selection::LeaseAction）；只取 merge_ready。
    # snapshot 提供 PR 的 head/thread/check/files 事实：CHANGELOG 核验（#309）
    # 直接读 open PR 自带的 files（gateway 已取，含 patch），不另发请求。
    #
    # pending_main_checks 为「已合并但 main 必需检查未全绿」的待确认表
    # （#326 的串行单位；由调用方从本地记录与 gateway 算出，元素带 issue/pr/
    # merge_commit/state/reason）。非空时整队阻塞：串行单位是
    # 「合并 → 等 main 必需检查全绿 → 下一张」，前一张没确认就不许后一张合。
    #
    # `verified_heads` 是「本机记录里这张卡的 PR 上一次通过 verify merge --pre
    # 的 head」，由调用方从运行记录读（`verified_head` 字段）。队列据此判断
    # 「当前 head 是否已核验」——没有它，`update_branch` 改完 head 后只要 CI
    # 绿，队列就会直接给 merge，把旧结论用到新 head 上。
    def plan(leases, snapshot, pending_main_checks: [], verified_heads: {})
      blocking = Array(pending_main_checks)
      unless blocking.empty?
        head = blocking.first
        return QueuePlan.new(entries: [], head: head[:issue] || head["issue"],
          step: "main_checks",
          blocked_by: head[:reason] || head["reason"] ||
            "已合并的 merge commit 的 main 必需检查未全绿，队列按串行单位等它确认再处理下一张")
      end

      ready = Array(leases).select { |lease| lease.action == "merge_ready" }
      entries = ready.map do |lease|
        pr = snapshot.pull_request(lease.pr.to_i)
        body = pr&.body
        pending_entries = changelog_entries(body)
        step, blocked = next_step(pr, pending_entries,
          verified_head: verified_heads[lease.issue.to_i])
        QueueEntry.new(
          issue: lease.issue,
          pr: pr&.number || lease.pr,
          head_sha: pr&.head_sha,
          step: step,
          blocked_by: blocked,
          changelog_pending: pending_entries
        )
      end.sort_by { |entry| entry.issue.to_i }

      head = entries.first
      QueuePlan.new(
        entries: entries,
        head: head&.issue,
        step: head&.step,
        blocked_by: head&.blocked_by
      )
    end

    # 单张 PR 的下一步。顺序与 §7.2 的链一致：核对归属 → verify --pre →
    # CHANGELOG 核验（只读，#309）→ 合并 → 等 main 必需检查全绿（#326）→ 释放租约。
    # CHANGELOG 核验吃快照里 PR 自带的 files（gateway 对 open PR 已取，
    # 含 patch），规划全程零额外请求。
    def next_step(pr, pending_entries, verified_head: nil)
      return ["verify_pre", "PR 不在快照内或已不是 open，先重新取快照"] if pr.nil?

      unless pr.open?
        return ["release", "PR 已合并，main 必需检查确认后跑 unclaim 释放租约"] if pr.merged?

        return ["verify_pre", "PR 已关闭但未合并，需人工裁决"]
      end

      # base 必须明确是 main：缺失不等于「未取到故放行」（与 scope.files 同口径）。
      unless pr.base == "main"
        return ["verify_pre", "PR 目标分支是 #{pr.base.inspect}（只允许 main；缺失即不可判定）"]
      end
      if pr.failing_checks.any?
        return ["verify_pre", "存在失败检查：#{pr.failing_checks.map { |c| c["name"] }.compact.join("、")}"]
      end
      if pr.unresolved_threads.any?
        return ["verify_pre", "有 #{pr.unresolved_threads.length} 条未解决 review thread"]
      end

      # BEHIND 的旧 base 结果不能阻塞 update_branch；更新后新 head 会重新
      # 跑必检与独立核验，旧 SKIPPED 不会因此变成通过。
      if pr.merge_state_status == "BEHIND"
        return ["update_branch", "PR ##{pr.number} 落后于 main，先 gh pr update-branch，之后必须重跑 verify merge --pre 与独立核验"]
      end

      # 先区分真实失败/未完成，再检查缺失或 SKIPPED：后者不能替代前者，
      # 也不能把「spec 没跑」笼统降级为 mergeStateStatus 非 CLEAN。
      if pr.pending_checks.any?
        return ["verify_pre", "仍有未完成的检查"]
      end

      # 必检 SKIPPED 不是通过，尤其旧 await-review 失败导致 spec/ameba 未跑时。
      # 必须先于 mergeStateStatus 判断，避免把「测试根本没跑」写成非 CLEAN。
      skipped = AdvisoryChecks.skipped_required(pr.gate_checks)
      unless skipped.empty?
        return ["verify_pre", "确定性必检被跳过，未实际执行：#{skipped.join("、")}"]
      end
      unsatisfied = AdvisoryChecks.unsatisfied_required(pr.gate_checks)
      unless unsatisfied.empty?
        return ["verify_pre", "确定性必检未实际成功：#{unsatisfied.join("、")}"]
      end

      # UNSTABLE 只表示有非必检失败；前面已逐项验证真实必检，不能因此
      # 等 CodeRabbit。BEHIND/DIRTY/BLOCKED/UNKNOWN 仍须各自处理。
      unless AdvisoryChecks.merge_state_gate_open?(pr)
        return ["verify_pre",
          "PR ##{pr.number} 的合并状态是 #{pr.merge_state_status.inspect}，仅 CLEAN 或必检全部成功的 UNSTABLE 可继续" \
          "（DIRTY=有冲突需先解决；BLOCKED=缺审批或分支保护未满足）"]
      end

      # head 必须已有核验记录。这是 update_branch 的直接后果：它改 head，
      # 旧 head 上的 `verify merge --pre` 结论随之作废。没有这道判定，
      # 「CI 全绿」就能把新 head 直接合并——而核验结论绑定的是被核验的
      # head 本身，不绑定 issue。（#309 起 CHANGELOG 核验是只读比对，
      # 不再改 head、不清核验记录。）
      #
      # 无核验记录（nil）同样不放行：合并前必须有一次针对这个 head 的核验。
      if verified_head.nil? || verified_head != pr.head_sha
        detail = verified_head.nil? ? "尚无核验记录" : "已核验的是 #{verified_head[0, 8]}，当前是 #{pr.head_sha[0, 8]}"
        return ["verify_pre", "PR ##{pr.number} 的 head 需要重新核验（#{detail}）：跑 verify merge --pre 与独立核验"]
      end

      # CHANGELOG 核验（#309）：声明了 marker 块的 PR 必须自带一致的
      # CHANGELOG.md 变更，核验不过卡在本步、由 worker 补提交。声明了块但
      # 条目为空也卡住——空块不能当作「已完成」静默放行。核验只读不改
      # head，通过即直接落到 merge。
      if pending_entries
        if pending_entries.empty?
          return ["changelog", "PR 正文声明了 sebas-changelog 块但没有条目：空块不算完成，补条目或删块"]
        end

        ok, reason = verify_changelog(pr.files, pending_entries, pr.number)
        return ["changelog", reason] unless ok
      end

      ["merge", "可执行 gh pr merge --squash --match-head-commit #{pr.head_sha}"]
    end
  end
end
