# frozen_string_literal: true

module SebasAgents
  # 非门禁的第三方检查（advisory）名单。
  #
  # #317：CodeRabbit 完全 advisory。它的任何状态或结论都不得进入 CI 判定：
  # pending 不代表 CI 未完成，cancelled/failure/timed_out 也不代表代码或测试失败。
  # 评审意见按证据处理；未解决 thread 仍由 verify merge --pre 独立校验。
  #
  # 边界：这只豁免 CodeRabbit 自身，不豁免 spec/ameba/verify 等确定性检查。
  # 只统计 gate_checks 时，advisory 也不能充当「已有 CI 结果」的证据。
  module AdvisoryChecks
    NAMES = ["CodeRabbit"].freeze

    # main 的确定性必检（#317）。这不是把 UNSTABLE 当成失败，而是要求
    # 真实必检实际成功：旧 workflow 被 await-review 跳过 spec/ameba 时，
    # GitHub 的 SKIPPED 不能冒充已经跑过测试。2026-12-22 起暂停 macOS 腿
    # （macos-ci），清单不含 "spec / macos-ci"；恢复时与分支保护同步加回。
    REQUIRED_CONTEXTS = [
      "spec / ubuntu-latest",
      "spec / windows-latest",
      "ameba",
      "verify"
    ].freeze

    module_function

    def advisory?(check)
      NAMES.include?(check["name"].to_s)
    end

    # 非 completed 才是未完成；API 小写与快照大写统一处理。
    def pending?(check)
      status = check["status"].to_s.upcase
      !status.empty? && status != "COMPLETED"
    end

    # 必检必须逐项实际成功。context 缺失不是「没有反证」，而是无法确认已运行，
    # 与 pending/failure/SKIPPED 一样拒绝放行；旧快照也须补齐完整四项夹具。
    def unsatisfied_required(checks)
      by_name = checks.select { |check| REQUIRED_CONTEXTS.include?(check["name"].to_s) }
        .group_by { |check| check["name"].to_s }
      REQUIRED_CONTEXTS.reject do |name|
        by_name.fetch(name, []).any? do |check|
          check["status"].to_s.casecmp?("completed") && check["conclusion"].to_s.casecmp?("success")
        end
      end
    end

    # #317：非必检的失败会让 GitHub 标 UNSTABLE；确定性必检实际成功后，
    # 该状态不表示代码或测试失败。BEHIND/DIRTY/BLOCKED/UNKNOWN 仍按原规则拒绝。
    def merge_state_gate_open?(pr)
      return true if pr.merge_state_status == "CLEAN"
      return false unless pr.merge_state_status == "UNSTABLE"

      pr.gate_checks.any? && pr.failing_checks.empty? && pr.pending_checks.empty? &&
        unsatisfied_required(pr.gate_checks).empty?
    end
    def skipped_required(checks)
      checks.select do |check|
        REQUIRED_CONTEXTS.include?(check["name"].to_s) &&
          check["status"].to_s.casecmp?("completed") &&
          check["conclusion"].to_s.casecmp?("skipped")
      end.map { |check| check["name"].to_s }.uniq
    end
  end
end
