require "./capture"
require "../platform/store/store"

# 澄清补全与捕获入库（capture.cr 的配套实现，M5.3-WP1）：
# T02 澄清态的后续——T07 补全重判（纯函数）与 Applier（入库/补全副作用面）。
module Sebas
  module Orchestration
    module CommitmentCapture
      # 补全依据（T07）：调用方（管理面，M5.3-WP2）从澄清对话收集后传入。
      # attention_at 为已换算的 UTC 时刻（时区由调用方先定）；condition 为
      # 可观察条件文本；immediate 表示立即可行动。
      record ClarifyBasis, attention_at : Time?, condition : String?, immediate : Bool = false

      # T07 重判产出：ok=false 时 state 无效，reason 说明拒绝依据
      # （clarify_by 已过走 T09 / 跟进依据仍缺 / 兜底晚于硬截止 / 矩阵无此边）。
      record ClarifyTarget, ok : Bool, state : String, reason : String

      # T07 补全重判（commitments-calendar-semantics.md §3.2 T07）：
      # ① 仅澄清态或 T08 暂缓行（dormant 且带缺失字段）可补全；
      # ② clarify_by 已过 → 拒绝（走 T09 超时取消，补全不豁免期限）；
      # ③ 缺失字段未补全 → 拒绝（v1 缺失字段单属跟进依据族，attention_at/
      #    condition/immediate 任一给出即视为补全）；
      # ④ 目标态：可观察条件给出 → waiting_condition（优先于 dormant）；否则
      #    关注时间在未来 → dormant、已到 → ready（immediate 即 ready）；
      # ⑤ 关注时间晚于硬截止 → 拒绝（T01/T03/T07 同源兜底一致性校验）；
      # ⑥ 目标态不在转移矩阵 → 拒绝（矩阵为唯一迁移事实源，fail-closed——
      #    如 dormant 暂缓行补全为 waiting_condition 矩阵无此边，被拒）。
      # 六条判定按语义文档 T07 条款直译，拆分打乱拒绝顺序的阅读线
      # ameba:disable Metrics/CyclomaticComplexity
      def self.clarify_target(c : ::Sebas::Platform::Store::CommitmentRow,
                              basis : ClarifyBasis, now : Time) : ClarifyTarget
        unless {"needs_clarification", "dormant"}.includes?(c.state)
          return ClarifyTarget.new(false, "", "仅澄清态或暂缓（T08 入 dormant 带缺失字段）可补全（当前 #{c.state}）")
        end
        if (cb = c.clarify_by) && (cb_at = parse_instant(cb))
          return ClarifyTarget.new(false, "", "clarify_by 已过（#{cb}）：走 T09 超时取消，补全不豁免期限") if now > cb_at
        end
        missing = c.missing_fields.try { |raw| Array(String).from_json(raw) }
        return ClarifyTarget.new(false, "", "无缺失字段记录，无需补全") if missing.nil? || missing.empty?
        basis_given = basis.immediate || basis.attention_at || basis.condition
        return ClarifyTarget.new(false, "", "补全依据缺失：#{missing.join("、")} 仍未给出") unless basis_given
        if cond = basis.condition
          return matrix_check(c, "waiting_condition",
            "可观察条件「#{cond}」给出：waiting_condition 优先于 dormant（T07），关注时间保留为兜底唤醒")
        end
        if at = basis.attention_at
          if (due = c.due_at) && (due_at = parse_instant(due)) && at > due_at
            return ClarifyTarget.new(false, "", "关注时间晚于硬截止（#{due}）：兜底唤醒失效，须调整（T01/T07 同源）")
          end
          target = at > now ? "dormant" : "ready"
          return matrix_check(c, target, "关注时间#{at > now ? "在未来" : "已到"}：#{target}（T07）")
        end
        matrix_check(c, "ready", "立即可行动：ready（T07）")
      end

      private def self.matrix_check(c : ::Sebas::Platform::Store::CommitmentRow,
                                    target : String, reason : String) : ClarifyTarget
        allowed = ::Sebas::Platform::Store::Store::COMMITMENT_TRANSITIONS[c.state]? || [] of String
        ClarifyTarget.new(allowed.includes?(target), target, reason)
      end

      private def self.parse_instant(s : String) : Time?
        Time.parse_rfc3339(s)
      rescue
        nil
      end

      # ---- 副作用面：入库与补全 ----

      class Applier
        getter store : ::Sebas::Platform::Store::Store

        def initialize(@store : ::Sebas::Platform::Store::Store)
        end

        # 捕获入库（Rejected 不得调）。id 由调用方生成（管理面负责唯一性，
        # v1 无 UUID 依赖）；plan_version=1、paused=false 为捕获初值。
        def capture(draft : Draft, id : String, now : Time) : ::Sebas::Platform::Store::CommitmentRow
          row = ::Sebas::Platform::Store::CommitmentRow.new(
            id: id, outcome: draft.outcome, source: draft.source,
            owner: draft.owner, state: draft.state,
            due_at: draft.due_at, prepare_window: draft.prepare_window,
            due_wall: nil, due_tz: nil,
            completion_condition: draft.completion_condition,
            followup_policy: draft.followup_policy, remind_policy: nil,
            plan_version: 1, paused: false,
            missing_fields: draft.missing_fields.try(&.to_json),
            clarify_by: draft.clarify_by, next_wake_at: draft.next_wake_at,
            wake_anchor_stale: false, ambiguous_local_time: draft.ambiguous_local_time,
            created_at: now.to_rfc3339, updated_at: now.to_rfc3339
          )
          @store.insert_commitment(row)
          row
        end

        # 澄清补全（T07）：状态经 transition_commitment!（guarded）迁移在前，
        # 字段经 update_commitment 清缺在后——DB CHECK 要求澄清态行必带
        # missing_fields/clarify_by，先清字段会撞 CHECK 迁移不了；
        # 「后续补全走 update 不新建」。两步非原子：迁移后更新失败时行已离
        # 澄清态，missing_fields 残留（CHECK 合法），下次补全按 T08 暂缓口径
        # 重判可续。拒绝即抛 ArgumentError（reason 带 T07/T09 依据）。
        def complete_clarification(row : ::Sebas::Platform::Store::CommitmentRow,
                                   basis : ClarifyBasis, now : Time) : ::Sebas::Platform::Store::CommitmentRow
          decision = CommitmentCapture.clarify_target(row, basis, now)
          unless decision.ok
            raise ArgumentError.new("补全被拒：#{decision.reason}")
          end
          @store.transition_commitment!(row.id, decision.state) if decision.state != row.state
          updated = ::Sebas::Platform::Store::CommitmentRow.new(
            id: row.id, outcome: row.outcome, source: row.source, owner: row.owner,
            state: decision.state, due_at: row.due_at, prepare_window: row.prepare_window,
            due_wall: row.due_wall, due_tz: row.due_tz,
            completion_condition: row.completion_condition,
            followup_policy: row.followup_policy, remind_policy: row.remind_policy,
            plan_version: row.plan_version, paused: row.paused,
            missing_fields: nil, clarify_by: nil,
            next_wake_at: basis.attention_at.try(&.to_rfc3339) || row.next_wake_at,
            wake_anchor_stale: row.wake_anchor_stale,
            ambiguous_local_time: row.ambiguous_local_time,
            created_at: row.created_at, updated_at: now.to_rfc3339
          )
          @store.update_commitment(updated)
          @store.commitment(row.id)
        end
      end
    end
  end
end
