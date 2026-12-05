# frozen_string_literal: true

module SebasAgents
  module Policy
    # scope 冲突预算（M4x-Parallel-WP2，#220 落地纯函数，M4x-Parallel-WP3，#221 接线；
    # #381 修订两类条目语义）。
    #
    # scope 是调度预算，不是沙箱：越界靠事后检测（worker 推送前自查 +
    # coordinator 合并队列前用 pr.files 复查），安全边界不依赖模型守约。
    # 条目分两类（normalize 归一后由 end_with?("/") 区分，匹配统一走 covers?）：
    #   - 目录前缀条目（以 / 结尾）：前缀互相包含即冲突——`src/` 与
    #     `src/bus/x.cr` 冲突，`src/bus/` 与 `src/keys/` 不冲突；
    #   - 文件条目（不带 /）：路径精确相等才覆盖——声明 `X` 后改 `X` 本身
    #     在预算内（#381 修复旧实现「改声明内文件仍越界」）；文件条目与其
    #     所在目录条目互判冲突（目录覆盖文件）。
    # 不猜测「同目录不同文件能否共存」。
    #
    # 缺 scope 语义（#315/#331 修订）：scope 缺省只表示**本卡**不参与并行——
    # 候选缺 scope 仍只在没有任何在途租约时可认领；在途租约缺 scope 不再冻结
    # 其他候选（旧口径「一张卡的元数据遗漏让整个 active milestone 停摆」废除）。
    # 候选与缺 scope 在途卡之间无从判定重叠，按不冲突处理，越界靠事后检测兜底。
    module Scope
      module_function

      # 校验并归一 Automation.scope 数组（可选字段；nil = 未声明）。
      # 规则（§6.1，#381 修订两类条目语义）：非空字符串数组；不含 `..`；不以
      # `/` 开头。归一后条目分两类，由 `end_with?("/")` 区分（判定只此一处，
      # 匹配统一走 `covers?`）：
      #   - 以 `/` 结尾 → **目录前缀**条目（原语义不变，向后兼容存量声明）；
      #   - 不带 `/`   → **单文件**条目，按路径精确匹配（#381：旧实现无条件补
      #     尾斜杠把文件条目改写成 `path/`，导致「改了声明内的文件仍越界」）。
      # 非法值上抛 InvalidPlan——scope 是调度预算，声明非法不能静默忽略。
      def normalize(values, issue_number: nil)
        return nil if values.nil?

        prefix = issue_number ? "##{issue_number} 的 " : ""
        raise InvalidPlan, "#{prefix}automation.scope 必须是字符串数组" unless values.is_a?(Array)
        raise InvalidPlan, "#{prefix}automation.scope 不能为空数组" if values.empty?

        values.map do |value|
          unless value.is_a?(String) && !value.empty?
            raise InvalidPlan, "#{prefix}automation.scope 条目必须是非空字符串"
          end
          raise InvalidPlan, "#{prefix}automation.scope 不允许 `..`（#{value.inspect}）" if value.include?("..")
          # 归一 ./ 前缀（./docs 与 docs 同义，须先归一再判冲突）。
          # 必须**反复**剥离：`././src/` 只剥一次会剩 `./src/`，它与 `src/`
          # 前缀互不包含，冲突判定就会漏判。
          value = value.sub(%r{\A(?:\./)+}, "")
          raise InvalidPlan, "#{prefix}automation.scope 不允许以 / 开头（#{value.inspect}）" if value.start_with?("/")
          raise InvalidPlan, "#{prefix}automation.scope 条目不能只剩空（#{value.inspect}）" if value.empty?

          value # 目录前缀保留尾 /；文件条目原值保留（两类语义见 covers?）
        end
      end

      # 条目对路径的覆盖判定（#381：两类条目语义的唯一判定点）。
      # 目录前缀条目（以 / 结尾）按前缀包含；文件条目按路径精确相等。
      def covers?(entry, path)
        entry.end_with?("/") ? path.start_with?(entry) : path == entry
      end

      # 宽松条目：顶层整目录（`docs/`、`src/`、`spec/`——只含一个路径段）。
      # 一条整目录声明会把同 milestone 的其余卡全部顶掉（`spec/` 挡住
      # `spec/admin/`，容量 2 形同虚设，#509）。这里**不**在冲突判定上给它们
      # 开口子：在途卡真的可能改到子目录里的任何文件，调度预算宁可从保守。
      # 它只用来在 reason 里给出「建议收窄」的提示——把宽松声明本身暴露出来。
      def broad_entry?(entry)
        entry.end_with?("/") && entry.count("/") == 1
      end

      # 非独占前缀（#509）：只有**整目录** `docs/` 本身不独占更窄的文档声明
      # （与 `CHANGELOG.md` 同属流程固定件的处理口径，#309）。更窄的
      # `docs/guide/` 之间仍按前缀包含判冲突——两张卡改同一份指南是真撞车。
      # 代码目录一律不在此列。
      SHARED_PREFIXES = ["docs/"].freeze

      def shared_prefix?(entry)
        SHARED_PREFIXES.include?(entry)
      end

      # 单对条目的冲突判定（#381 两类语义 +#509 整目录 docs 非独占）：
      #   1. 任一侧是整目录 `docs/` → 不冲突；
      #   2. 其余仍按 covers? 对称判定——目录×目录 = 前缀互含；文件×文件 =
      #      相等；文件×目录/目录×文件 = 文件落在目录条目内。
      def conflicting_pair?(a, b)
        return false if shared_prefix?(a) || shared_prefix?(b)

        covers?(a, b) || covers?(b, a)
      end

      # 冲突判定：空数组/nil（未声明）不参与——缺 scope 语义由 blocking_lease 处理。
      def conflict?(scope_a, scope_b)
        return false if scope_a.nil? || scope_b.nil?

        scope_a.any? { |a| scope_b.any? { |b| conflicting_pair?(a, b) } }
      end

      # 候选与在途租约之间的阻断判定（§6.2 Q4=A；#331 修订）。
      # 返回 [原因文本, 对方 issue 号] 或 nil（可并行）。两条规则按序：
      #   1. 候选缺 scope：只有在没有任何在途租约时才放行（本卡不参与并行）；
      #   2. 前缀包含即冲突（缺 scope 的在途卡不参与比较，不再冻结候选）。
      # 原因文本直接进 excluded.detail，保持与 next 的措辞一致口径。
      def blocking_lease(candidate_scope, active_leases, suggestion: [])
        return nil if active_leases.empty?

        if candidate_scope.nil?
          other = active_leases.first
          reason = "候选缺 scope，只能在无其他在途租约时认领（在途 ##{other[:issue]}）"
          hint = suggestion_hint(suggestion)
          reason = "#{reason}；#{hint || NO_SUGGESTION_HINT}"
          return [reason, other[:issue]]
        end

        hit = active_leases.find { |lease| conflict?(candidate_scope, lease[:scope]) }
        return nil unless hit

        reason = "scope 与在途 ##{hit[:issue]} 重叠（#{overlap_detail(candidate_scope, hit[:scope])}）"
        # 只点名**真正覆盖候选**的整目录条目（#509 复核 L2）：`docs/` 这类非独占
        # 条目即便出现在在途 scope 里也不构成冲突，不该建议去收窄它。
        broad = Array(hit[:scope]).select do |entry|
          broad_entry?(entry) && candidate_scope.any? { |narrow| conflicting_pair?(narrow, entry) }
        end
        reason = "#{reason}；在途 ##{hit[:issue]} 的 #{broad.map { |entry| "`#{entry}`" }.join("、")}" \
                 " 是整目录声明，建议收窄到子目录后重试（#509）" unless broad.empty?
        [reason, hit[:issue]]
      end

      # 考察正文的反引号路径作为「补 scope」建议（#509）。只做建议，不参与
      # 调度判定——§2.2 单源化：正文里的链接、数字与自然语言不改变调度结果，
      # 所以这里输出的是给人/给 agent 的可执行提示，而不是自动推断出的 scope。
      def suggestion_hint(suggestion)
        list = Array(suggestion).reject(&:empty?)
        return nil if list.empty?

        "建议补 scope（照抄本卡正文里的真实改动面）：#{list.map { |path| "`#{path}`" }.join("、")}"
      end

      # 命中的条目对，用于 reason 里说清重叠在哪（判定与 conflict? 同一套，
      # 含 #509 的宽松条目例外——否则 reason 会列出「其实不算冲突」的条目对）。
      def overlap_detail(scope_a, scope_b)
        pairs = scope_a.product(scope_b).select do |a, b|
          conflicting_pair?(a, b)
        end
        pairs.map { |a, b| a == b ? a : "#{a} ↔ #{b}" }.uniq.join("；")
      end

      # 把在途 issue 转成 budget 输入。scope 归一失败按未声明处理：
      # 在途卡的声明非法不该静默变成「不冲突」；缺 scope 在途卡不再冻结
      # 其他候选（#331），按不冲突处理。
      def lease_of(issue)
        raw = issue.automation.is_a?(Hash) ? issue.automation["scope"] : nil
        scope = begin
          normalize(raw, issue_number: issue.number)
        rescue InvalidPlan
          nil
        end
        {issue: issue.number, scope: scope}
      end

      # 每张工作包 PR 都必须携带这些文件（#309 方案 A：worker 开 PR 时自带
      # CHANGELOG.md 条目变更，队列只读核验）。它们出现在 pr.files 里不是
      # worker 越界——scope 声明的是卡的功能面，流程固定件不进 scope 预算；
      # 若一并判越界，合规 PR 会被自己的越界检测挡成 needs_human。
      SHARED_PROCESS_PATHS = ["CHANGELOG.md"].freeze

      # 从变更清单里剔掉流程固定件的路径。非数组原样返回，让 violations 自己报
      # 「形状不对」——这里不替它兜底。
      def without_shared_process_paths(files)
        return files unless files.is_a?(Array)

        files.reject do |file|
          paths = candidate_paths(file)
          # 空候选路径必须留下——`[].all?` 恒真，会把它当流程固定件删掉，
          # 于是 `violations([])` 返回 nil（零变更）静默放行。留下它，
          # violations 会按「解析不出路径」拒绝。
          !paths.empty? && paths.all? { |path| SHARED_PROCESS_PATHS.include?(path) }
        end
      end

      # 越界检测（§6 §F14）：PR 变更文件必须落在租约 scope 内。
      # scope 是调度预算、不是沙箱——这里只做事后检测，越界即停本卡。
      #
      # **租约缺 scope 不算越界**：Q4=A 给缺 scope 的语义是「独占容量」——
      # 它由认领侧（blocking_lease）承担，表现为不许开新卡。把同一件事再当成
      # 越界，等于让存量缺 scope 的租约永久 needs_human：既没机会开新卡，也
      # 不能合并已有 PR，比串行还退。§6 只把「事后检测」限定为「worker 干了
      # scope 外的事」，缺声明不是干错事。
      #
      # 清单自身的缺失与畸形**一律先拒**，与 scope 无关：`violations(nil, nil)`
      # 或 `violations({}, nil)` 若因缺 scope 直接返回 nil，非法输入就被静默放行。
      # 校验顺序是「先看输入形状，再看能不能判」，不是反过来。
      # 返回 nil（未越界）或错误描述字符串。
      def violations(files, lease_scope)
        return "PR 变更文件清单未取回，无法判定越界" if files.nil?
        # 非数组同样是「取回的形状不对」：Array("x") 会变成 ["x"]、Array({}) 变
        # 空数组，后者会被当成「零变更」静默放行。显式拒绝，交由调用方 fail-closed。
        return "PR 变更文件清单不是数组（#{files.class}），无法判定越界" unless files.is_a?(Array)
        outside = []
        unparsable = 0
        files.each do |file|
          paths = candidate_paths(file)
          if paths.empty?
            # 解析不出路径就等于「无从判定」——按越界计，不放行。
            unparsable += 1
            next
          end
          # 重命名条目要查两个路径：原路径也可能落在 scope 外（搬走别人的
          # 文件同样是越界），只查新路径会漏。覆盖判定统一走 covers?（#381：
          # 目录前缀条目按前缀包含，文件条目按路径精确相等）。
          paths.each do |path|
            outside << path unless lease_scope.nil? || lease_scope.any? { |entry| covers?(entry, path) }
          end
        end
        # 解析不出路径与 scope 无关：先判它，缺 scope 也不能把畸形条目放过。
        if outside.empty? && unparsable.positive?
          return "PR 变更条目有 #{unparsable} 条解析不出路径，无法判定越界"
        end
        # 形状已校验、条目也都能解析，缺 scope 到此才算「无从比较」。
        return nil if lease_scope.nil?

        outside.uniq!
        return nil if outside.empty?

        text = "变更文件不在 scope 内：#{outside.first(5).join("、")}" \
          "#{outside.length > 5 ? " 等 #{outside.length} 个" : ""}"
        text += "（另有 #{unparsable} 条解析不出路径）" if unparsable.positive?
        text
      end

      # 正文里「看起来像仓库路径」的反引号片段，作为补 scope 的建议（#509）。
      # 三条边界：只取反引号里的行内代码；必须整体像路径（允许 `:` 行号尾缀，
      # 取路径部分）；URL、句子片段与含空白的片段一律不当路径。
      # 返回值只用于提示，绝不写回 automation，也不影响任何调度判定。
      SUGGESTION_LIMIT = 8
      PATH_TOKEN = %r{\A[A-Za-z0-9_.@+~-]+(?:/[A-Za-z0-9_.@+~-]+)*/?\z}
      LINE_SUFFIX = /:\d+(?:-\d+)?\z/
      # 无 scheme 的主机名（`github.com/owner/repo`、`example.com/a/b`）也是
      # `PATH_TOKEN` 形状，但它是链接不是仓库路径（#509 复核 S2）。
      DOMAIN_LIKE = /\A[a-z0-9-]+(?:\.[a-z0-9-]+)+(?::\d+)?\z/i
      ANCHOR_SUFFIX = /#[A-Za-z0-9_-]+\z/
      NO_SUGGESTION_HINT = "建议人工补 scope（本卡正文里没有可识别的仓库路径）"

      def suggested_scope(body)
        return [] unless body.is_a?(String)
        return [] unless body.valid_encoding?

        body.scan(/`([^`\n]{1,160})`/).flatten.filter_map do |raw|
          token = raw.strip.sub(%r{\A(?:\./)+}, "").sub(ANCHOR_SUFFIX, "").sub(LINE_SUFFIX, "")
          next if token.empty? || token.include?("..") || token.start_with?("/", "~", "//")
          next if token.include?("//")
          next unless PATH_TOKEN.match?(token)
          next if DOMAIN_LIKE.match?(token.split("/").first.to_s)
          next unless token.include?("/") || token.match?(/\.(?:rb|cr|sh|ya?ml|md|json)\z/)

          token
        end.uniq.first(SUGGESTION_LIMIT)
      end

      # 一条变更记录涉及的路径：filename（或 :path）加上重命名前的
      # previous_filename。两项都查，任一越界即算越界。
      def candidate_paths(file)
        if file.is_a?(Hash)
          [file["filename"] || file[:path],
            file["previous_filename"] || file[:previous_filename]].compact
        else
          [file].compact
        end.select { |path| path.is_a?(String) && !path.empty? }
      end

      def leases_of(issues)
        Array(issues).map { |issue| lease_of(issue) }
      end

      # 候选过滤（plan 与 evaluate_milestone 共用）：与在途租约冲突的候选
      # 进 excluded。返回 [ready, excluded_rows]；excluded 行含 reason/other。
      # 候选之间不比：它们不是同时在途，每次 claim 只取一张，下一轮会重算。
      # 缺 scope 的候选额外带「建议补 scope」（#509）——正文路径只进提示文本。
      def filter_candidates(candidates, active_leases)
        return [candidates, []] if active_leases.empty?

        ready = []
        excluded = []
        candidates.each do |issue|
          scope = issue.automation.is_a?(Hash) ? issue.automation["scope"] : nil
          suggestion = scope.nil? ? suggested_scope(issue.body) : []
          reason, other = blocking_lease(scope, active_leases, suggestion: suggestion)
          if reason
            excluded << {issue: issue.number, reason: reason, other: other, scope: scope,
                         suggestion: suggestion}
          else
            ready << issue
          end
        end
        [ready, excluded]
      end
    end
  end
end
