require "json"
require "../log"

# 受控重计划（M10-WP6 #834，unattended-recovery.md §12）：LLM 生成结构化
# 「失败解释 + 重计划建议」，输入只含脱敏错误、允许的 checkpoint 摘要、工具
# 元数据与剩余预算；模型不获得重复副作用的裁决权——retry/reconcile 与预算
# 仍由 RecoveryDecision（§6 纯函数）决定。
#
# 闸规则（§12）：
# - 仅包含既有安全动作（workflow 已声明、replay: safe、未改幂等键）的建议
#   可按原权限校验后执行（auto_ok——执行仍走 Engine 既有工具面，不扩权限）
# - 新增或改变 effectful 动作 → needs_confirmation（用户确认建议，不静默应用）
# - 建议载荷出现 hardline/审批/白名单/幂等键/执行身份等禁改键 → invalid
# - 建议重试标记指向 outcome_unknown 副作用 → rejected（§12：模型不获得
#   重复副作用裁决权，retry/reconcile 归 §6 纯函数）
#
# provider 失败不卡恢复 worker：生成入口全部 rescue，失败归 nil（无建议，
# 恢复按确定性路径继续）。
module Sebas
  module Orchestration
    module Replan
      Log = ::Sebas::Log.for("orchestration.replan")

      # 建议载荷禁改键（§12「不可由模型修改」闭集）：出现在建议 JSON 顶层或
      # 动作条目即整体 invalid。
      FORBIDDEN_KEYS = %w[hardline approval tools_allow tools.allow idempotency_key identity allowlist]

      # 建议条目（单动作）：tool 必填；args 为脱敏后的参数对象；replay 必须
      # 与 workflow 既有声明一致（改变 replay = 改变 effectful 语义）。
      record SuggestedAction, tool : String, args : ::JSON::Any, replay : String

      # 解析后的建议：解释 + 动作列表 + 目标标记（可选）。
      record Suggestion, explanation : String, actions : Array(SuggestedAction), retry_target : String?

      # 闸裁决闭集：auto_ok（既有安全动作，可按原权限执行）/ needs_confirmation
      # （新增或改变 effectful，待用户确认）/ rejected（确定性拒绝）。
      enum GateVerdict
        AutoOk
        NeedsConfirmation
        Rejected
      end

      record GateResult, verdict : GateVerdict, reason : String

      # LLM 输入构建（§12：脱敏错误 + checkpoint 摘要 + 工具元数据 + 剩余预算）。
      # 字段全部来自恢复记录 payload 与 workflow 声明——不含参数正文、secret
      # 或完整敏感响应。
      record PromptInput, run_id : String, action_id : String, error_code : String,
        error_message : String, checkpoint : String?, tool_meta : Array(Hash(String, String)),
        attempts_left : Int32, deadline_at : String?

      def self.build_prompt(input : PromptInput) : String
        tools = input.tool_meta.map do |meta|
          %({"name": #{meta["name"]?.to_json}, "replay": #{meta["replay"]?.to_json}})
        end.join(",")
        <<-PROMPT
          你是无人值守 workflow 的失败分析助手。只输出 JSON，不输出其他文字。
            输出形状：{"explanation": string, "retry_target": string?,
            "actions": [{"tool": string, "args": object, "replay": "safe"|"effectful"}]}
            约束：只能建议 workflow 已声明的工具；不得建议新增 effectful 动作；
            不得修改审批、工具白名单、幂等键。
            失败 run: #{input.run_id}
            失败动作: #{input.action_id}
            错误码: #{input.error_code}
            错误摘要: #{input.error_message[0, 200]}
            checkpoint: #{input.checkpoint || "none"}
            可用工具: [#{tools}]
            剩余自动尝试: #{input.attempts_left}
            deadline: #{input.deadline_at || "none"}
          PROMPT
      end

      # 解析 LLM 输出为 Suggestion；任何形状偏差（非 JSON、缺 explanation、
      # 动作缺 tool/replay、出现禁改键）→ nil（invalid，调用方按无建议处理）。
      def self.parse(text : String) : Suggestion?
        doc = ::JSON.parse(text)
        explanation = doc["explanation"]?.try(&.as_s?)
        return if explanation.nil? || explanation.empty?
        return if forbidden_key?(doc.as_h)
        actions = parse_actions(doc)
        return if actions.nil?
        Suggestion.new(explanation[0, 400], actions, doc["retry_target"]?.try(&.as_s?))
      rescue
        nil
      end

      # 动作条目解析（独立方法守 parse 圈复杂度）；形状偏差 → nil。
      private def self.parse_actions(doc : ::JSON::Any) : Array(SuggestedAction)?
        actions = [] of SuggestedAction
        (doc["actions"]?.try(&.as_a?) || [] of ::JSON::Any).each do |item|
          hash = item.as_h?
          next if hash.nil?
          return if forbidden_key?(hash)
          tool = hash["tool"]?.try(&.as_s?)
          replay = hash["replay"]?.try(&.as_s?) || ""
          next if tool.nil? || tool.empty?
          next unless %w[safe effectful].includes?(replay)
          args = hash["args"]? || ::JSON::Any.new({} of String => ::JSON::Any)
          actions << SuggestedAction.new(tool, args, replay)
        end
        actions
      end

      # 确定性应用闸（§12）：对既有安全动作的建议 → AutoOk；新增/改变
      # effectful → NeedsConfirmation；指向 outcome_unknown 副作用的重试建议
      # → Rejected（裁决权归 §6）。
      def self.gate(suggestion : Suggestion, workflow_actions : Array(ReplanWorkflowAction),
                    outcome_unknown_action_id : String?) : GateResult
        suggestion.actions.each do |act|
          return rejected("建议出现禁改语义") unless %w[safe effectful].includes?(act.replay)
          declared = workflow_actions.find(&.id.==(act.tool))
          if declared.nil?
            # 新增动作：effectful 必须用户确认；safe 动作也属新增 → 确认
            return needs_confirmation("新增动作 #{act.tool}（#{act.replay}）未经用户确认不得执行")
          end
          # 既有动作：effectful 语义改变（原 safe 改 effectful）→ 确认
          return needs_confirmation("动作 #{act.tool} 改变 effectful 语义需用户确认") if act.replay == "effectful" && declared.replay != "effectful"
          # 指向 outcome_unknown 副作用的重试建议 → 模型无裁决权（§12）
          return rejected("不得建议重试 outcome_unknown 副作用（#{outcome_unknown_action_id}）") if declared.id == outcome_unknown_action_id && declared.replay != "safe"
        end
        # 重试目标指向 outcome_unknown 动作同样拒绝
        return rejected("不得重试 outcome_unknown 副作用") if suggestion.retry_target && suggestion.retry_target == outcome_unknown_action_id
        GateResult.new(GateVerdict::AutoOk, "仅含既有安全动作")
      end

      private def self.forbidden_key?(hash : Hash(String, ::JSON::Any)) : Bool
        hash.keys.any? { |key| FORBIDDEN_KEYS.any? { |forbidden| key.downcase.includes?(forbidden) } }
      end

      private def self.needs_confirmation(reason : String) : GateResult
        GateResult.new(GateVerdict::NeedsConfirmation, reason)
      end

      private def self.rejected(reason : String) : GateResult
        GateResult.new(GateVerdict::Rejected, reason)
      end

      # workflow 动作的闸侧投影（id/replay 元数据，不含 args 正文）。
      record ReplanWorkflowAction, id : String, replay : String

      # 共享 deadline（§7「恢复上下文携带共享 deadline」）：由失败时刻 +
      # workflow 声明的 deadline_seconds 计算；未声明 → nil（WP3 口径不变）。
      def self.deadline_at(failed_at : ::Time, deadline_seconds : Int32?) : ::Time?
        failed_at + deadline_seconds.seconds if deadline_seconds
      end
    end
  end
end
