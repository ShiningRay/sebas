# frozen_string_literal: true

module SebasAgents
  # main 必需检查等待器（#313 / WP #326）：Evidence 串行点退场后，合并队列的
  # 串行单位改为「上一张 merge commit 的 main 必需检查全绿」。
  #
  # 本模块是纯判定：给足分支保护必检清单、commit 的 check runs 与 commit
  # statuses、合并等待起点与当前时间，产出四态结论，不发任何请求。
  # 数据由 gateway 抓取（fetch_commit_required_checks），CLI 只为「确有
  # 待确认合并」的 commit 调用，规划路径不为常态多付请求。
  #
  # 四态语义（全部 fail-closed，只有 green 放行）：
  #   - green   ：全部必检已完成且成功。串行点解除。
  #   - pending ：仍有必检未完成，或缺项但未超时。轮询等待，原因可观察。
  #   - failed  ：有必检已确定失败/取消。停队，等人工恢复（重跑或回退后，
  #               重跑出绿即自动解除；记录释放同样解除）。
  #   - timeout ：缺项或未完成且已超时。停队等人工，绝不静默放行。
  #
  # 聚合口径（#336 review）：GitHub 对同名 context 要求 check run 与 commit
  # status **都**通过——任一路失败即失败，任一路未完成即等待，两路全成才放行。
  # check runs 以 `name` 索引，commit statuses 以 `context` 索引（REST 字段名
  # 不同，混用会把 status 全部当缺失）。
  module MainChecks
    # 缺项宽限窗口：merge commit 刚落 main 时 workflow 触发有秒级延迟，
    # 「必检一项都不在」不能立即判死。超过该窗口仍凑不齐必检即 timeout。
    TIMEOUT_SECONDS = 1800

    # 分支保护对必检失败态的口径：这些结论不再可能变绿。
    # check runs 写 conclusion，commit status 写 state，统一小写比对。
    FAILED_CONCLUSIONS = %w[
      failure error cancelled timed_out action_required startup_failure stale
    ].freeze

    # 无法定序的哨兵（同名多份运行时间戳缺失/相同，#336 review round 2）：
    # 结论与成功判定都不成立，必检停在 pending（可观察、可超时、可人工
    # 恢复），绝不产出假绿。
    AMBIGUOUS = {"ambiguous" => true}.freeze

    Result = Data.define(:state, :reason, :pending, :failed, :missing) do
      def green?
        state == "green"
      end

      def to_h
        {
          "state" => state,
          "reason" => reason,
          "pending" => pending,
          "failed" => failed,
          "missing" => missing
        }.compact
      end
    end

    module_function

    # 纯判定入口。required 为分支保护必检 context 名单（字符串数组）；
    # check_runs / statuses 分别是 REST commits/:sha/check-runs 与 /status
    # 的结果（形状非法按不可判定处理，不产出假绿）。
    # merged_at 是等待起点（合并时刻或 commit 的 committer date，#336 review：
    # 必须由调用方给足，gateway 从 commit API 取 commit_date 兜底），缺失或
    # 无法解析时不判超时——宁可多等也不误判，起点由抓取层保证存在。
    def evaluate(required:, check_runs:, statuses:, merged_at: nil, now: Time.now.utc,
      timeout: TIMEOUT_SECONDS)
      names = Array(required).map(&:to_s)
      if names.empty?
        return Result.new(state: "failed",
          reason: "必检清单为空或未取到（分支保护读取失败即拒绝合并）",
          pending: [], failed: [], missing: [])
      end

      runs = index(check_runs, "check_runs", "name")
      stats = index(statuses, "statuses", "context")

      failed = names.select do |name|
        [runs[name], stats[name]].compact.any? do |entry|
          FAILED_CONCLUSIONS.include?(conclusion_of(entry))
        end
      end
      unless failed.empty?
        return Result.new(state: "failed", reason: "main 必检已失败：#{failed.join('、')}。" \
          "停队等人工恢复（重跑通过或回退后重试，不得直接合下一张）",
          pending: [], failed: failed, missing: [])
      end

      pending = names.select do |name|
        [runs[name], stats[name]].compact.any? { |entry| !success?(entry) }
      end
      missing = names.reject { |name| runs.key?(name) || stats.key?(name) }

      if pending.empty? && missing.empty?
        return Result.new(state: "green", reason: "main 必检全部通过",
          pending: [], failed: [], missing: [])
      end

      overdue = timeout_exceeded?(merged_at, now: now, timeout: timeout)
      detail = (pending + missing).join("、")
      if overdue
        Result.new(state: "timeout", reason: "main 必检超 #{timeout} 秒未全绿（#{detail}）。" \
          "停队等人工核对：重跑 workflow、检查 runner 或人工确认后释放记录恢复队列",
          pending: pending, failed: [], missing: missing)
      else
        Result.new(state: "pending", reason: "等待 main 必检完成：#{detail}",
          pending: pending, failed: [], missing: missing)
      end
    end

    # 数据形状守卫：响应必须给出数组，节点必须有非空标识（check runs 认
    # `name`，commit statuses 认 `context`），否则丢弃该节点。整体形状非法时
    # 返回空表——全部必检视为 missing，走 pending/timeout 分支。
    #
    # 同名多份运行（重跑/旧 suite 残留，#336 review round 2）：按时间戳取
    # 最新，不依赖数组顺序；时间戳缺失或相同无法定序时用 AMBIGUOUS 哨兵
    # 占位（既非成功也非终败），该必检保持未放行状态。
    def index(payload, key, id_field)
      nodes = payload.is_a?(Hash) ? payload[key] : nil
      return {} unless nodes.is_a?(Array)

      nodes.each_with_object({}) do |node, by_id|
        id = node.is_a?(Hash) ? node[id_field] : nil
        next unless id.is_a?(String) && !id.empty?

        by_id[id] = newer_of(by_id[id], node)
      end
    rescue StandardError
      {}
    end

    # 比较两份同名运行，返回较新者。时间戳来源：check runs 认
    # completed_at/started_at，commit status 认 updated_at/created_at。
    def newer_of(current, node)
      return node if current.nil?

      a = stamp_of(current)
      b = stamp_of(node)
      return AMBIGUOUS if a.nil? && b.nil?
      return current if b.nil?
      return node if a.nil?
      return node if b > a
      return current if a > b

      AMBIGUOUS # 时间戳相同无法定序：保持未放行
    end

    def stamp_of(entry)
      return nil unless entry.is_a?(Hash)

      raw = entry["completed_at"] || entry["updated_at"] || entry["started_at"] || entry["created_at"]
      return nil if raw.nil? || raw.to_s.empty?

      Time.iso8601(raw.to_s)
    rescue ArgumentError
      nil
    end

    # check runs 写 conclusion，commit status 写 state；统一小写返回。
    def conclusion_of(entry)
      return nil unless entry.is_a?(Hash)

      value = entry["conclusion"] || entry["state"]
      value.to_s.downcase
    end

    # check runs 用 status/conclusion；commit status 无 status 字段，
    # state 直接表达终态。非 completed 的 check run 一律不算成功。
    def success?(entry)
      return false unless entry.is_a?(Hash)

      status = entry["status"].to_s.upcase
      return false if !status.empty? && status != "COMPLETED"

      conclusion_of(entry) == "success"
    end

    def timeout_exceeded?(merged_at, now:, timeout:)
      return false if merged_at.nil? || merged_at.to_s.empty?

      stamp = merged_at.is_a?(Time) ? merged_at : Time.iso8601(merged_at.to_s)
      stamp < now - timeout
    rescue ArgumentError
      # 时间戳读不出来按未超时处理：等待（可观察、可人工恢复）优于误判死锁。
      # 正常路径的等待起点由 gateway 的 commit_date 兜底（#336 review），
      # 本分支只剩极端数据损坏场景。
      false
    end
  end
end
