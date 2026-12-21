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

    # 同一必检在过渡期的别名（ci.yml 矩阵：macos 的 runner 名曾按事件切换——
    # PR 事件叫 spec / macos-latest，push 事件用自托管 runner 叫 spec / macos-ci；
    # 2026-12-21 起统一为 spec / macos-ci，分支保护名单亦已同步）。旧名保留为
    # 别名，让切换时仍在飞的旧运行可被认领。等待器核的是 main merge commit，
    # 新旧名字是同一必检的两种落名。
    CONTEXT_ALIASES = {
      "spec / macos-ci" => ["spec / macos-ci", "spec / macos-latest"]
    }.freeze    # 分支保护对必检失败态的口径：这些结论不再可能变绿。
    # check runs 写 conclusion，commit status 写 state，统一小写比对。
    FAILED_CONCLUSIONS = %w[
      failure error cancelled timed_out action_required startup_failure stale
    ].freeze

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

    # 纯判定入口。required 为分支保护必检清单：字符串（context 名）或
    # {"context" => 名, "app_id" => n}（绑定了提供方 App 的条目，#336 review
    # round 3：绑定项只认该 App 的 check run，其他 App 的同名成功项不得放行）。
    # check_runs / statuses 分别是 REST commits/:sha/check-runs 与 /status
    # 的结果（形状非法按不可判定处理，不产出假绿）。
    # merged_at 是等待起点（合并时刻或 commit 的 committer date，#336 review：
    # 必须由调用方给足，gateway 从 commit API 取 commit_date 兜底），缺失或
    # 无法解析时不判超时——宁可多等也不误判，起点由抓取层保证存在。
    def evaluate(required:, check_runs:, statuses:, merged_at: nil, now: Time.now.utc,
      timeout: TIMEOUT_SECONDS)
      entries = normalize_required(required)
      if entries.nil?
        return Result.new(state: "failed",
          reason: "必检清单含非法项（空名/未知形状），拒绝整份清单，不缩小必检集合",
          pending: [], failed: [], missing: [])
      end
      if entries.empty?
        return Result.new(state: "failed",
          reason: "必检清单为空或未取到（分支保护读取失败即拒绝合并）",
          pending: [], failed: [], missing: [])
      end

      runs = index(check_runs, "check_runs", "name")
      stats = index(statuses, "statuses", "context")

      failed = entries.select do |entry|
        candidates_for(entry, runs, stats).any? do |node|
          FAILED_CONCLUSIONS.include?(conclusion_of(node))
        end
      end
      unless failed.empty?
        names = failed.map { |entry| entry["context"] }
        return Result.new(state: "failed", reason: "main 必检已失败：#{names.join('、')}。" \
          "停队等人工恢复（重跑通过或回退后重试，不得直接合下一张）",
          pending: [], failed: names, missing: [])
      end

      pending = entries.select do |entry|
        candidates_for(entry, runs, stats).any? { |node| !success?(node) }
      end
      missing = entries.reject { |entry| candidates_present?(entry, runs, stats) }
      if pending.empty? && missing.empty?
        return Result.new(state: "green", reason: "main 必检全部通过",
          pending: [], failed: [], missing: [])
      end

      overdue = timeout_exceeded?(merged_at, now: now, timeout: timeout)
      detail = (pending.map { |e| e["context"] } + missing.map { |e| e["context"] }).join("、")
      if overdue
        Result.new(state: "timeout", reason: "main 必检超 #{timeout} 秒未全绿（#{detail}）。" \
          "停队等人工核对：重跑 workflow、检查 runner 或人工确认后释放记录恢复队列",
          pending: pending.map { |e| e["context"] }, failed: [], missing: missing.map { |e| e["context"] })
      else
        Result.new(state: "pending", reason: "等待 main 必检完成：#{detail}",
          pending: pending.map { |e| e["context"] }, failed: [],
          missing: missing.map { |e| e["context"] })
      end
    end

    # 归一必检清单：字符串 → {"context" => 名}；哈希取 context/app_id。
    # 任何非法项（空名/未知形状）→ nil：调用方拒绝**整份**清单，不得缩小
    # 必检集合（#336 review round 5——跳过非法项会对部分损坏清单假绿）。
    def normalize_required(required)
      entries = []
      Array(required).each do |item|
        case item
        when String
          return nil if item.empty?

          entries << {"context" => item, "app_id" => nil}
        when Hash
          name = item["context"] || item["name"]
          return nil unless name.is_a?(String) && !name.empty?

          entries << {"context" => name, "app_id" => item["app_id"]}
        else
          return nil
        end
      end
      entries
    end

    # 一个必检条目的候选事实：先按绑定 App 筛选同名 check run（#336 review
    # round 4：筛选必须发生在同名折叠**之前**，否则较新的外来运行会遮蔽绑定
    # App 的较早成功运行），再在筛选结果里取最新；commit status 无提供方身份，
    # 绑定 App 的必检不得由 status 替代（round 4 安全项）。未绑定时 status
    # 照常参与，与分支保护自身口径一致。
    def candidates_for(entry, runs, stats)
      facts = [pick_run(entry, runs)]
      facts << pick_status(entry, stats) unless entry["app_id"]
      facts.compact
    end

    def candidates_present?(entry, runs, stats)
      return true if pick_run(entry, runs)
      return false if entry["app_id"] # 绑定项没有本 App 运行即事实缺失

      pick_status(entry, stats) ? true : false
    end

    # 跨别名取该必检的运行：别名集合里所有同名运行合并后再按 App 筛选、
    # 取最新（pick_latest），别名只是同一个必检的不同落名。
    def pick_run(entry, runs)
      list = names_for(entry["context"]).flat_map { |name| Array(runs[name]) }
      pick_latest(list.select { |node| candidate_app?(entry, node) })
    end

    def pick_status(entry, stats)
      list = names_for(entry["context"]).flat_map { |name| Array(stats[name]) }
      pick_latest(list)
    end

    def names_for(context)
      CONTEXT_ALIASES.fetch(context, [context])
    end

    def candidate_app?(entry, node)
      return true unless entry["app_id"]

      app_id_of(node) == entry["app_id"]
    end

    # 提供方 ID：REST check run 的真实形状是嵌套 app.id（#336 review
    # round 4）；兼容顶层 app_id 的归一化形状。
    def app_id_of(node)
      return nil unless node.is_a?(Hash)

      node.dig("app", "id") || node["app_id"]
    end

    # 数据形状守卫：响应必须给出数组，节点必须有非空标识（check runs 认
    # `name`，commit statuses 认 `context`），否则丢弃该节点。整体形状非法时
    # 返回空表——全部必检视为 missing，走 pending/timeout 分支。
    #
    # 同名节点不在此处折叠（#336 review round 4）：按名分组保留全部运行，
    # App 筛选发生在取最新之前（candidates_for → pick_latest）。
    def index(payload, key, id_field)
      nodes = payload.is_a?(Hash) ? payload[key] : nil
      return {} unless nodes.is_a?(Array)

      by_id = {}
      nodes.each do |node|
        id = node.is_a?(Hash) ? node[id_field] : nil
        next unless id.is_a?(String) && !id.empty?

        # 不用 Hash.new([])：共享的默认数组会让 << 把所有节点灌进同一个
        # 对象，各名字互相串台（经典 Ruby 坑）。
        by_id[id] = (by_id[id] || []) + [node]
      end
      by_id
    rescue StandardError
      {}
    end

    # 同名多份运行取最新（重跑/旧 suite 残留，#336 review round 2/3/4）：
    # 按时间戳取最大者；最大时间并列 → 携带该时间戳的歧义哨兵（后续更新的
    # 唯一运行可以替换它，历史并列不随数组顺序翻案）；任一运行缺时间戳同样
    # 歧义（无法排除它才是最新）。两种歧义都保持未放行，绝不产出假绿。
    def pick_latest(list)
      return nil if list.nil? || list.empty?
      # 单份运行无需定序：时间戳缺失不构成歧义（真实 API 恒带时间戳，
      # 测试/离线夹具常缺——单节点没有「谁是最新」的问题）。
      return list.first if list.length == 1

      stamps = list.map { |node| [node, stamp_of(node)] }
      max = stamps.map { |_, stamp| stamp }.max
      return ambiguous_at(max) if stamps.any? { |_, stamp| stamp.nil? }

      winners = stamps.select { |_, stamp| stamp == max }
      winners.length == 1 ? winners.first.first : ambiguous_at(max)
    end

    # 歧义哨兵携带发生歧义的时间戳：更晚的唯一运行可替换，不更晚则保持。
    def ambiguous_at(timestamp)
      {"ambiguous" => true, "stamp" => timestamp}
    end

    def stamp_of(entry)
      return nil unless entry.is_a?(Hash)
      # 歧义哨兵自带发生歧义的时间戳：唯一更新的运行可据此替换它。
      return entry["stamp"] if entry["ambiguous"]

      raw = entry["completed_at"] || entry["updated_at"] || entry["started_at"] || entry["created_at"]
      return nil if raw.nil? || raw.to_s.empty?

      Time.iso8601(raw.to_s)
    rescue ArgumentError
      nil
    end

    # 结论取值：check runs 认 conclusion，commit status 认 state。
    def conclusion_of(entry)
      return nil unless entry.is_a?(Hash)

      value = check_run?(entry) ? entry["conclusion"] : entry["state"]
      value.to_s.downcase
    end

    # 节点类型分派（#336 review round 3）：check run 以 status/conclusion
    # 表达进度与结论，commit status 以 state 表达终态。按字段存在性判型，
    # 缺失元数据的节点不算成功——不得把「没写 status」当成已完成。
    def check_run?(entry)
      entry.key?("conclusion") || entry.key?("status")
    end

    # check run：必须显式 status=COMPLETED 且 conclusion=success；
    # commit status：必须显式 state=success。缺失字段一律不算通过。
    def success?(entry)
      return false unless entry.is_a?(Hash)

      if check_run?(entry)
        entry["status"].to_s.upcase == "COMPLETED" && entry["conclusion"].to_s.downcase == "success"
      else
        entry["state"].to_s.downcase == "success"
      end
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
