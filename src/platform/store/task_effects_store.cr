# frozen_string_literal: true

# 成员任务副作用持久化（M4.2-WP2）：Store 的 reopen 拆分——沿
# ExpectationStoreMethods 模式，承载 fork 成员 payload 的 effects 读写，
# 缩小大 Store 文件的修改耦合（CodeRabbit 体量拆分建议）。
module Sebas
  module Platform
    module TaskEffectsStoreMethods
      # 成员任务 payload 读取（M4.2-WP2）：join 回写聚合成员副作用清单用
      def task_payload(task_id : String) : String?
        @db.query_one?("SELECT payload FROM tasks WHERE id = ?", task_id) do |reader|
          reader.read(String?)
        end
      end

      # 成员任务 payload 的 effects 合并写（M4.2-WP2）：保留既有键，仅替换
      # effects 数组——ledger 序列化的唯一落库通道。**不更新 updated_at**：
      # any 模式获胜成员按 tasks.updated_at 最小值判定（expectations.cr），
      # 副作用落库刷新时间戳会扰动先后证据。
      def update_task_effects(task_id : String, effects : String) : Nil
        # payload 可能是 NULL 或非 JSON 文本（主对话生成的任务不写成员 payload）：
        # 非 JSON 一律回落 '{}'，否则 json() 会以 malformed JSON 失败。
        changed = @db.exec(
          "UPDATE tasks SET payload = json_set(" \
          "CASE WHEN json_valid(payload) THEN payload ELSE '{}' END, '$.effects', json(?)) WHERE id = ?",
          effects, task_id).rows_affected
        raise ::Sebas::Platform::Store::StoreError.new("unknown task #{task_id}") if changed == 0
      end
    end
  end
end
