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

    module_function

    def advisory?(check)
      NAMES.include?(check["name"].to_s)
    end

    # 非 completed 才是未完成；API 小写与快照大写统一处理。
    def pending?(check)
      status = check["status"].to_s.upcase
      !status.empty? && status != "COMPLETED"
    end
  end
end
