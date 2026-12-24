# frozen_string_literal: true

module Sebas
  module Orchestration
    # run id → 原 trigger event id：去 `run:<workflow>:` 前缀与 `:replay:<n>` 后缀。
    # 重放 run 的副作用去重必须与原始 run 同一组键。
    module RunId
      extend self

      def trigger_scope_for(run_id : String) : String
        rest = run_id.sub(/^run:[^:]+:/, "")
        rest.sub(/:replay:\d+\z/, "")
      end

      # run id → 原 Run id：仅剥 `:replay:<n>` 后缀（恢复记录按原 Run 身份锚定）。
      def original_for(run_id : String) : String
        run_id.sub(/:replay:\d+\z/, "")
      end
    end
  end
end
