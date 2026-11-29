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
    # GitHub 的 SKIPPED 不能冒充已经跑过测试。
    REQUIRED_CONTEXTS = [
      "spec / ubuntu-latest",
      "spec / macos-latest",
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

    # 必检凡已出现就必须实际成功。另把 SKIPPED 的必检单列：
    # 它是旧 await-review 失败导致 spec/ameba 未运行的实证，不得冒充通过。
    # 缺少某个 context 本身不改变旧快照语义；其他确定性检查仍按原规则判定。
    def unsatisfied_required(checks)
      present = checks.select { |check| REQUIRED_CONTEXTS.include?(check["name"].to_s) }
      present.reject do |check|
        check["status"].to_s.casecmp?("completed") && check["conclusion"].to_s.casecmp?("success")
      end.map { |check| check["name"].to_s }.uniq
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
