# Run 恢复层仓储（M5.1-WP4）：Store 的 reopen 拆分——无新表（Run/ledger 复用
# 既有 tasks/intents/leases/ledger，time-semantics-storage.md §4），本文件只承载
# outcome_unknown 标记读写（循 wake_store.cr 同款拆分约定）。
module Sebas
  module Platform
    module Store
      # Store include 本 module 获得 Run 恢复层读写方法（include 行在 store.cr class Store 内）。
      module RunRecoveryStoreMethods
        # outcome_unknown 标记（验收②「走人工/下一检查点复核路径而非盲目重试」）：
        # result 写结构化 JSON（RunRecovery.unknown_result 产物）。仅非终态任务
        # 可标——done/failed 已有确定结果，不得覆写（终态保护，guard UPDATE）。
        def record_run_outcome_unknown(task_id : String, result : String) : Nil
          changed = @db.exec(
            "UPDATE tasks SET result = ?, updated_at = ? WHERE id = ? AND status NOT IN ('done', 'failed')",
            result, now, task_id
          ).rows_affected
          raise ::Sebas::Platform::Store::StoreError.new(
            "outcome_unknown 标记失败：任务 #{task_id} 不存在或已终态") if changed == 0
        end

        # 任务 result 读取（Run 三态读回用，与 task_payload 对称）。
        def task_result(task_id : String) : String?
          @db.query_one?("SELECT result FROM tasks WHERE id = ?", task_id) do |reader|
            reader.read(String?)
          end
        end
      end
    end
  end
end
