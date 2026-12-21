# frozen_string_literal: true

require "json"
require "./registry"
require "../agents/skills/manage"
require "../agents/skills/usage"
require "../agents/skills/curator"

# 技能工具面（M7.4-WP2，#445；契约 skill-sedimentation.md §5、§9）。
#
# 三个工具，与既有工具命名/声明风格一致：
# - `skills.list`（只读）：紧凑索引，不返回正文。
# - `skills.view`（低风险写）：按名称取 SKILL.md 正文或 references/ 下文件，并记 usage 计数。
# - `skills.manage`（写）：create/patch/write_file/remove_file/archive，批量原子提交。
#
# 权限边界（§9「技能不能绕过 tools.allow、审批或 sandbox 边界」）：
# 写工具声明 `SideEffect::Irreversible`——它经 `Tools::Executor` 的 L3 审批门
# 执行（未批不执行 fail-closed），与 fork 等不可逆动作同一条链。这是刻意的：
# 技能正文会进 system prompt，等于把内容注入每一次后续请求，属不可逆影响。
# `tools.allow` 白名单仍照常裁剪（Registry#restrict_to），技能工具不是后门。
module Sebas
  module Tools
    class SkillsListTool < Tool
      # 库根由装配方传入（Gateway 用与注入同一根）；nil = 无技能库（空索引）。
      def initialize(@root : String? = nil)
        super("skills.list",
          "List skills (name / description / role / path) as a compact index; does not return bodies",
          ReplaySemantics::Safe, Risk::Low, SideEffect::ReadOnly)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        root = @root
        return ToolResult.success("(no skills library)") if root.nil?

        entries = ::Sebas::Agents::Skills::Manager.new(root).index
        return ToolResult.success("(no skills)") if entries.empty?
        lines = entries.map do |entry|
          locked = entry.locked ? " [locked]" : ""
          role = entry.role ? " role:#{entry.role}" : ""
          "- #{entry.name}#{locked}#{role}: #{entry.description} (#{entry.path})"
        end
        ToolResult.success(lines.join("\n"))
      rescue ex : ::Exception
        # 只读工具内部失败（M10-WP1 盘点）：无未知效应，但瞬态/永久不可判定
        # ——稳定码不带分类，不猜（无自动恢复资格）
        ToolResult.fail("skills.list failed: #{ex.message}", "internal_error", nil)
      end
    end

    class SkillsViewTool < Tool
      # 声明为 FileWrite 而不是 ReadOnly，因为本工具会写 `.usage.json` 计数
      # （M7.4-WP4 #444）。首版声明 ReadOnly 是错的：`Executor#record_side_effect`
      # 对 ReadOnly 直接 return，于是"只读工具"悄悄产生了未记账的写副作用，
      # 与 ReplaySemantics/审批语义冲突。读到的正文仍是 Safe 重放，但写入的
      # 计数让它必须按 FileWrite 记账。
      def initialize(@root : String? = nil)
        super("skills.view",
          "Read one skill's SKILL.md body, or a file under its references/ (args: name, file?). " \
          "Also records usage counters, so it is a low-risk write.",
          ReplaySemantics::Effectful, Risk::Low, SideEffect::FileWrite)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        root = @root
        return ToolResult.fail("skills.view: no skills library configured", "not_configured", ErrorCategory::Permanent) if root.nil?

        name = args["name"]?.try(&.as_s?)
        return ToolResult.fail("skills.view requires name", "invalid_args", ErrorCategory::Permanent) if name.nil? || name.empty?
        file = args["file"]?.try(&.as_s?)
        body = ::Sebas::Agents::Skills::Manager.new(root).view(name, file)
        # usage 计数（M7.4-WP4 #444）：只记「读到了正文」这一次，不记失败——
        # 失败调用不代表技能被使用，记进去会污染 stale 判定。
        ::Sebas::Agents::Skills::UsageStore.new(root).record(name, file ? "view" : "use")
        ToolResult.success(body)
      rescue ex : ::Sebas::Agents::Skills::ManageError
        ToolResult.fail("skills.view: #{ex.message}", "not_found", ErrorCategory::Permanent)
      rescue ex : ::Exception
        # 正文已读但 usage 计数是否落盘未知（FileWrite 声明）：outcome_unknown
        ToolResult.fail("skills.view failed: #{ex.message}", "io_error", ErrorCategory::OutcomeUnknown)
      end
    end

    class SkillsManageTool < Tool
      # with_approval 保留给装配方：声明为 Irreversible 即已进 L3 审批门，
      # 本工具不自行判定审批结果（判据单一化，避免两处口径）。
      def initialize(@root : String? = nil)
        super("skills.manage",
          "Create/patch/archive skills or write/remove references (atomic batch). " \
          "Args: operations[] each {op: create|patch|write_file|remove_file|archive, " \
          "name, description?, body?, role?, path?, content?}",
          ReplaySemantics::Effectful, Risk::High, SideEffect::Irreversible)
      end

      def run(args : JSON::Any, ctx : ToolContext) : ToolResult
        root = @root
        return ToolResult.fail("skills.manage: no skills library configured", "not_configured", ErrorCategory::Permanent) if root.nil?

        ops = parse_ops(args)
        return ops if ops.is_a?(ToolResult)

        results = ::Sebas::Agents::Skills::Manager.new(root).commit(ops, actor(ctx))
        # patch 计数（#444）：只有落在「改了已有技能」上才算 patch——create 是
        # 新建、write_file 是附件，都不代表「这个技能被修正过」。
        usage = ::Sebas::Agents::Skills::UsageStore.new(root)
        results.each { |res| usage.record(res.name, "patch") if res.op == "patch" }
        summary = results.map { |res| "#{res.op} #{res.detail}" }.join("; ")
        ToolResult.success("applied #{results.size} operation(s): #{summary}")
      rescue ex : ::Sebas::Agents::Skills::ManageError
        ToolResult.fail("skills.manage: #{ex.message}", "manage_rejected", ErrorCategory::Permanent)
      rescue ex : ::Exception
        # 批量提交中断可能部分生效（L3 Irreversible）：outcome_unknown
        ToolResult.fail("skills.manage failed: #{ex.message}", "io_error", ErrorCategory::OutcomeUnknown)
      end

      # 操作者标识进 ledger：会话加账号足以追溯到「哪个会话改的」，
      # 不落用户名等个人信息（契约 §8 审计只要求可追溯）。
      private def actor(ctx : ToolContext) : String
        "#{ctx.session_key}@#{ctx.account_id}"
      end

      private def parse_ops(args : JSON::Any) : Array(::Sebas::Agents::Skills::Op) | ToolResult
        raw = args["operations"]?
        return ToolResult.fail("skills.manage requires a non-empty operations array", "invalid_args", ErrorCategory::Permanent) if raw.nil?
        array = raw.as_a?
        return ToolResult.fail("skills.manage operations must be an array", "invalid_args", ErrorCategory::Permanent) if array.nil?
        return ToolResult.fail("skills.manage requires a non-empty operations array", "invalid_args", ErrorCategory::Permanent) if array.empty?

        ops = [] of ::Sebas::Agents::Skills::Op
        array.each_with_index do |item, index|
          hash = item.as_h?
          return ToolResult.fail("operations[#{index}] must be an object", "invalid_args", ErrorCategory::Permanent) if hash.nil?
          op = hash["op"]?.try(&.as_s?)
          name = hash["name"]?.try(&.as_s?)
          if op.nil? || op.empty?
            return ToolResult.fail("operations[#{index}] requires op", "invalid_args", ErrorCategory::Permanent)
          end
          if name.nil? || name.empty?
            return ToolResult.fail("operations[#{index}] requires name", "invalid_args", ErrorCategory::Permanent)
          end
          ops << ::Sebas::Agents::Skills::Op.new(
            op: op, name: name,
            body: hash["body"]?.try(&.as_s?),
            description: hash["description"]?.try(&.as_s?),
            role: hash["role"]?.try(&.as_s?),
            path: hash["path"]?.try(&.as_s?),
            content: hash["content"]?.try(&.as_s?),
            force: hash["force"]?.try(&.as_bool?) || false,
          )
        end
        ops
      end
    end
  end
end
