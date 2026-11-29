# frozen_string_literal: true

module SebasAgents
  module Policy
    # 依赖判定（#315/#331 单源化）：执行依赖只认 GitHub 原生 blocked_by；
    # kind 由互斥 label 表达；正文里的链接、数字、标题与自然语言不改变调度结果。
    #
    # Automation 块只剩两件元数据：order（数组，字典序）与 scope（可选预算）；
    # 迁移期 external 数组自身为唯一声明（不再要求复制进 depends_on，
    # 也不再存在 depends_on 字段）。gate: 前置已废除。
    module Dependencies
      ARRAY_FIELDS = %w[external].freeze

      # 单卡前置上限（#331）：超过即依赖图非法，fail-closed。
      MAX_DEPS_PER_CARD = 100

      module_function

      # 解析并校验 Automation 块；返回 nil 表示非工作包或未登记。
      def automation_for(issue)
        block = JsonBlock.one(issue.body, "automation", subject: "issue ##{issue.number}")
        return nil unless block

        raise InvalidPlan, "##{issue.number} 的 automation 必须是对象" unless block.is_a?(Hash)
        order = block["order"]
        unless order.is_a?(Array) && order.all? { |part| part.is_a?(Integer) && part >= 0 }
          raise InvalidPlan, "##{issue.number} 的 automation.order 必须是非负整数数组"
        end
        ARRAY_FIELDS.each do |field|
          raise InvalidPlan, "##{issue.number} 的 automation.#{field} 必须显式写出数组" if block.key?(field) && !block[field].is_a?(Array)
        end
        # depends_on / kind / schema 已废除（#331）：残留声明按结构非法拒绝，
        # 不静默读取——否则旧卡会装作迁移完成。
        %w[depends_on kind].each do |legacy|
          raise InvalidPlan, "##{issue.number} 的 automation.#{legacy} 已废除（#331）：请迁移到 blocked_by / kind label" if block.key?(legacy)
        end

        # scope（M4x-Parallel-WP2，#220；Proposal §6.1）：可选字段，校验并归一
        # 尾部 `/`——非法值上抛（调度预算声明非法不能静默忽略），nil 保持 nil。
        block["scope"] = Scope.normalize(block["scope"], issue_number: issue.number) if block.key?("scope")

        block
      end

      def evaluate(issue, snapshot)
        automation = issue.automation
        return Model::Evaluation.new(status: "invalid", reasons: ["##{issue.number} 缺 Automation 块"]) unless automation

        # kind 互斥 label（#331）：恰一个非 work_package 的 kind label 才算分流；
        # 同时打两个必须 invalid_plan，不能静默取其一。
        labels = issue.kind_labels
        if labels.length > 1
          return Model::Evaluation.new(status: "invalid",
            reasons: ["##{issue.number} 的 kind label 必须恰一个：#{labels.sort.inspect}"])
        end

        status = "ready"
        reasons = []

        # 单源：执行依赖只认原生 blocked_by（#331）。正文与 Automation 里的
        # 任何编号都不参与依赖判定。
        declared = issue.blocked_by
        if declared.length > MAX_DEPS_PER_CARD
          reasons << "##{issue.number} 的前置 #{declared.length} 条超过上限 #{MAX_DEPS_PER_CARD}"
          status = "invalid"
        end

        # 迁移期 external：数组自身为唯一声明；随 Evidence 退场停止判定，
        # 由 #315/#332 迁移为真实前置，迁移完成前保持阻塞。
        Array(automation["external"]).each do |item|
          key = "external:#{item.to_s.delete_prefix("external:")}"
          reasons << "##{issue.number} 的 #{key} 已停止判定（Evidence 退出阻塞链，#326）：须迁移为真实前置（#315/#332）"
          status = "blocked" if status == "ready"
        end

        declared.each do |number|
          result = evaluate_issue_dependency(number, issue, snapshot)
          status = "invalid" if result.invalid?
          status = "blocked" if result.status == "blocked" && status == "ready"
          reasons.concat(result.reasons)
        end

        Model::Evaluation.new(status: status, reasons: reasons)
      rescue InvalidPlan => e
        Model::Evaluation.new(status: "invalid", reasons: [e.message])
      end

      def evaluate_issue_dependency(number, issue, snapshot)
        target = snapshot.issue(number)
        # 快照缺前置是“未知/未满足”，不是元数据冲突（§2.3 最后一句）。
        return Model::Evaluation.new(status: "blocked", reasons: ["前置 ##{number} 不在快照内"]) unless target

        # 完成语义只看 GitHub 原生状态（#326）：state=CLOSED 且
        # state_reason=COMPLETED。not_planned 冒充完成仍被拒绝。
        unless target.completed?
          detail = target.closed? ? "state_reason=#{target.state_reason.inspect}" : "仍 open"
          return Model::Evaluation.new(status: "blocked", reasons: ["前置 ##{number} #{detail}"])
        end

        # 已 completed 的 issue 若仍是执行中 status，说明状态迁移未收口。
        if target.working?
          return Model::Evaluation.new(status: "invalid",
            reasons: ["前置 ##{number} 已关闭但仍为 status=#{target.status}"])
        end

        Model::Evaluation.new(status: "ready", reasons: ["前置 ##{number} 已完成"])
      rescue InvalidPlan => e
        Model::Evaluation.new(status: "invalid", reasons: [e.message])
      end

      # 整批候选：blocked_by 引用存在、单卡不超上限、无环、计划顺序唯一。
      # 使用已注入 Automation 的候选集，避免读到快照里未解析的副本。
      def validate_graph(issues, snapshot)
        problems = []
        by_number = issues.to_h { |issue| [issue.number, issue] }
        known = (snapshot.issues.map(&:number) + by_number.keys).uniq

        issues.each do |issue|
          issue.blocked_by.each do |dependency|
            problems << [issue.number, "引用了快照外的前置 ##{dependency}"] unless known.include?(dependency)
          end
          next unless issue.blocked_by.length > MAX_DEPS_PER_CARD

          problems << [issue.number, "前置 #{issue.blocked_by.length} 条超过上限 #{MAX_DEPS_PER_CARD}"]
        end

        issues.group_by { |issue| issue.automation["order"] }
          .select { |_order, items| items.length > 1 }
          .each do |order, items|
            problems << [items.first.number,
              "计划顺序 #{order.inspect} 重复：#{items.map(&:number).join("、")}"]
          end

        cycles(by_number).each do |cycle|
          problems << [cycle.first, "依赖成环：#{cycle.join(" → ")}"]
        end

        problems
      end

      def cycles(by_number)
        state = Hash.new(:unvisited)
        stack = []
        found = []

        visit = lambda do |number|
          case state[number]
          when :done then return
          when :visiting
            start = stack.index(number) || 0
            found << (stack[start..] + [number])
            return
          end

          state[number] = :visiting
          stack.push(number)
          issue = by_number[number]
          issue&.blocked_by&.each do |dependency|
            visit.call(dependency) if by_number.key?(dependency)
          end
          stack.pop
          state[number] = :done
        end

        by_number.each_key { |number| visit.call(number) }
        found.uniq
      end
    end
  end
end
