require "json"
require "../platform/store/store"
require "../channels/base"
require "../orchestration/approvals/approvals"

# 工具注册表（M0-WP6，A9 升级）：replay/risk 为类型级字段（design.md §7.3/§10.3）；
# 决策级幂等走 memo（first-write-wins）；日志全程脱敏（A9）。
module Sebas
  module Tools
    Log = Sebas::Log.for("tools")

    # 重放语义（Pi §4 二分）：只读/整文件写=Safe 可重跑；未标注一律 Effectful 不重跑
    enum ReplaySemantics
      Safe
      Effectful
    end

    # 风险级别（§10.3 审批链分层；M0 不接审批，M2-WP4 消费）
    enum Risk
      Low
      Medium
      High
    end

    # 副作用四级（M4.2-WP2，semantics §2.1 Q6 矩阵行维度）：join 回写策略
    # 按成员执行期间发生过的最高级别选格——L0 只读结论直并；L1 文件写触发
    # 指纹冲突检测；L2 共享/网络写清单回写（幂等键防重复）；L3 不可逆叠加
    # §7 审批链（M2-WP4 接）。与 Risk（审批分层）正交：两维度独立声明。
    enum SideEffect
      ReadOnly
      FileWrite
      NetWrite
      Irreversible
    end

    # 单条副作用记录（semantics §2.2 矩阵通则 1「副作用已发生不隐瞒」）：
    # 工具名 + 副作用级 + 目标（文件路径 / 会话键 / 内容摘要）+ 时间。
    record Effect, tool : String, side_effect : String, target : String, at : String,
      post_digest : String = "", pre_digest : String = "", approval : String = "" do
      def to_json_object : Hash(String, JSON::Any)
        {
          "tool"        => JSON::Any.new(tool),
          "side_effect" => JSON::Any.new(side_effect),
          "target"      => JSON::Any.new(target),
          "at"          => JSON::Any.new(at),
          "post_digest" => JSON::Any.new(post_digest),
          "pre_digest"  => JSON::Any.new(pre_digest),
          # L3 不可逆的审批凭证（decision reason，semantics §7「凭证随 L1 回写」）
          "approval" => JSON::Any.new(approval),
        }
      end
    end

    # 副作用台账（M4.2-WP2）：成员执行期间经由 ToolContext.ledger 收集，
    # join 回写时并入 join.report.effects（只读工具不入账）。
    class EffectsLedger
      getter entries : Array(Effect)

      def initialize
        @entries = [] of Effect
      end

      def record(tool : String, side_effect : SideEffect, target : String,
                 post_digest : String = "", pre_digest : String = "",
                 approval : String = "") : Nil
        @entries << Effect.new(tool, side_effect.to_s.underscore, target,
          ::Time.utc.to_rfc3339, post_digest, pre_digest, approval)
      end

      # 各路径成员写前现状摘要（该路径最新一条 file_write 条目）——配合 fork
      # 基线检测「父在成员写前已改动/创建」的漂移（会被成员写覆盖掩盖）。
      def written_pre_digests : Hash(String, String)
        @entries.select { |e| e.side_effect == "file_write" && !e.pre_digest.empty? }
          .each_with_object(Hash(String, String).new) do |e, hash|
            hash[e.target] = e.pre_digest
          end
      end

      # L1 文件写涉及的路径集（指纹冲突检测的对比清单）
      def written_paths : Array(String)
        paths = @entries.select { |e| e.side_effect == "file_write" }.map(&.target)
        paths.uniq!
      end

      # 各路径成员写后的内容摘要（该路径最新一条 file_write 条目）——
      # 冲突检测基线：成员写后状态 vs 回写时现状（semantics §2.2 L1）。
      def written_digests : Hash(String, String)
        @entries.select { |e| e.side_effect == "file_write" && !e.post_digest.empty? }
          .each_with_object(Hash(String, String).new) do |e, hash|
            hash[e.target] = e.post_digest
          end
      end
    end

    # 工具错误分类闭集（M10-WP1，unattended-recovery.md §4）：恢复裁决只认
    # 机器可读 category，不从自由文本猜"应该安全"。自动恢复资格：
    # transient=还须满足 replay/幂等/预算条件；permanent=无；needs_user=只进
    # waiting_user；outcome_unknown=只可 reconcile 或等待用户。
    enum ErrorCategory
      Transient
      Permanent
      NeedsUser
      OutcomeUnknown

      # 机器可读名（JSON/日志/task.end）：小写 snake_case，闭集成员稳定。
      def json_name : String
        case self
        in .transient?       then "transient"
        in .permanent?       then "permanent"
        in .needs_user?      then "needs_user"
        in .outcome_unknown? then "outcome_unknown"
        end
      end

      # json_name 逆映射：未知名返回 nil（不猜分类，fail-closed）。
      def self.from_json_name(name : String) : ErrorCategory?
        case name
        when "transient"       then Transient
        when "permanent"       then Permanent
        when "needs_user"      then NeedsUser
        when "outcome_unknown" then OutcomeUnknown
        end
      end
    end

    # 工具结果（M0-WP6）：ok/output/error/digest 四字段外，M10-WP1 增结构化
    # 错误面 code/category/retry_after（unattended-recovery.md §4）。
    # 兼容约束：四参位置构造不变；code/category 为 nil = 未分类错误，不具
    # 自动恢复资格（旧式 error 工厂即此形态）；retry_after 仅 transient 语义
    # 有效，非 transient 经 fail 归一为 nil。
    record ToolResult, ok : Bool, output : String, error : String?, digest : String? = nil,
      code : String? = nil, category : ErrorCategory? = nil, retry_after : Int32? = nil do
      # digest（M4.2-WP2）：文件写类工具随结果返回实际写入内容的摘要——
      # 冲突检测基线必须对应写入字节，写入后重读会被并发改动污染。
      def self.success(output : String, digest : String? = nil) : ToolResult
        new(true, output, nil, digest)
      end

      def ok? : Bool
        ok
      end

      # 兼容工厂：未分类错误（code/category nil）——无自动恢复资格。
      def self.error(message : String) : ToolResult
        new(false, "", message)
      end

      # 结构化错误工厂（M10-WP1）：code 稳定码 + category 闭集分类；category
      # 允许 nil（有稳定码但不可判定恢复面，同样无自动恢复资格）。
      # retry_after 仅 transient 存储其余归一 nil（§4：可选项只属于瞬态）。
      def self.fail(message : String, code : String, category : ErrorCategory?,
                    retry_after : Int32? = nil) : ToolResult
        stored = category == ErrorCategory::Transient ? retry_after : nil
        new(false, "", message, nil, code, category, stored)
      end

      # 上次运行被中断、状态未知——不重跑，交上层决策（fail-closed）。
      # 兼容保留：error 文本仍带 "interrupted: " 前缀（人读）；机器面改走
      # code="interrupted" + category=outcome_unknown（§4：消费者不再解析前缀）。
      def self.interrupted(message : String) : ToolResult
        fail("interrupted: #{message}", "interrupted", ErrorCategory::OutcomeUnknown)
      end
    end

    # 对账三值（M10-WP5 #833，unattended-recovery.md §11）：applied=确定证据
    # 证明效应已生效；not_applied=确定证据证明未发生；unknown=证据不足（远程
    # 服务无可靠回执必须落此值）。evidence 脱敏后入恢复账本。
    record ReconcileVerdict, outcome : Symbol, evidence : String do
      def applied? : Bool
        outcome == :applied
      end

      def not_applied? : Bool
        outcome == :not_applied
      end

      def unknown? : Bool
        outcome == :unknown
      end
    end

    # 工具运行上下文：会话/账号维度 + 持久层句柄（scope 由构造器保证，Hermes contextvar 教训反面）。
    # ledger（M4.2-WP2）：副作用台账可选挂载——nil 时 effectful 工具执行
    # 只返回结果不入账（非分身调用路径行为不变）。
    # approvals/unattended/approval_mode（M4.2-WP3 §7）：L3 不可逆工具执行前
    # 必经 Approvals::Center.request（未批不执行 fail-closed）；unattended
    # 默认 true（无人值守 deny），分身上下文固定 true，父 agent 交互路径可 false。
    record ToolContext,
      session_key : String,
      account_id : String,
      event_id : String,
      store : Platform::Store::Store,
      ledger : EffectsLedger? = nil,
      approvals : ::Sebas::Orchestration::Approvals::Center? = nil,
      unattended : Bool = true,
      approval_mode : String = "deny",
      # 协作 turn 的链路跳数（#186）：绑定启动本 turn 的 delivery——message_agent
      # 缺省 hops 取此值而非会话 memo（同会话多链路并发时 memo 会被新链覆盖）
      collab_hops : Int64? = nil,
      # 终答自动回投（主 turn 守卫）：AgentRuntime 的 round_ctx 置 true——
      # 本轮终答由 gateway.process_message 自动发回会话来源，message.send
      # 再发往同一来源三元组会被拒绝（否则用户收到工具消息 + 终答两条）；
      # gateway 执行该自动投递时构造的 ctx 保持 false（那次投递本身合法）。
      auto_deliver_final_reply : Bool = false

    abstract class Tool
      getter name : String
      getter description : String
      getter replay : ReplaySemantics
      getter risk : Risk
      # 副作用四级归属（M4.2-WP2 §2.1）：默认只读——写类工具显式声明，
      # 防新增工具漏标静默按只读处理。
      getter side_effect : SideEffect

      def initialize(@name : String, @description : String, @replay : ReplaySemantics, @risk : Risk,
                     @side_effect : SideEffect = SideEffect::ReadOnly)
      end

      abstract def run(args : JSON::Any, ctx : ToolContext) : ToolResult

      # 副作用自记账声明（M4.2-WP2 CodeRabbit）：默认 false——Executor 通用
      # 记账覆盖；实际写入路径只有工具自身可知时（如 file.write 的 base_dir
      # 解析）覆写为 true 并自行入账（Executor 跳过防重复/错路径）。
      def self_records_effects? : Bool
        false
      end

      # 审批前置规则闸（M8.4-WP3 #498，契约 command-execution.md §6.2）：
      # Executor 在 Approvals::Center 之前调用。返回非 nil 即拒绝——不产生
      # 审批请求，也不受 approval.mode=off / memo 影响。默认无闸。
      def preflight(args : JSON::Any, ctx : ToolContext) : String?
        nil
      end

      # 审批卡摘要（契约 §6.1）：默认脱敏参数 JSON；工具可渲染成更完整的
      # 可读形态（如命令行的完整命令与 cwd）。
      def approval_summary(args : JSON::Any) : String
        Registry.redact(args)
      end

      # 审批决策是否可复用 memo（§6.1）：命令类工具不复用，避免「重复调用
      # 免询问」；其余工具维持既有 first-write-wins 语义。
      def reuses_approval_memo? : Bool
        true
      end

      # 结果对账（M10-WP5 #833，unattended-recovery.md §11）：可选能力——
      # 工具覆写并在有确定证据时返回 applied/not_applied，无足够证据（含
      # 远程服务无可靠回执）必须返回 unknown，不得以「调用没报错」推断
      # applied。默认无能力（nil）→ 恢复路径按 Q6 进入 waiting_user。
      # evidence 必须脱敏（不含参数正文/凭据），写账本前长度截断。
      def reconcile_capable? : Bool
        false
      end

      def reconcile(args : JSON::Any, ctx : ToolContext) : ReconcileVerdict?
        nil
      end
    end

    # 重名注册（M8.3-WP6）：桥接层要求冲突显式失败，不静默覆盖。
    class ConflictError < Exception
    end

    class Registry
      @tools = Hash(String, Tool).new
      @mutex = Mutex.new

      def register(tool : Tool) : Nil
        @mutex.synchronize { @tools[tool.name] = tool }
      end

      # 冲突即拒绝（契约 §8.1「重名直接拒绝注册并报告冲突」）：
      # 不覆盖、不自动加后缀——调用方拿到 ConflictError 自行决策。
      def register!(tool : Tool) : Nil
        @mutex.synchronize do
          raise ConflictError.new("tool already registered: #{tool.name}") if @tools.has_key?(tool.name)
          @tools[tool.name] = tool
        end
      end

      # 衰减过滤用（M4.3-WP1）：移除白名单外工具
      def unregister(name : String) : Nil
        @mutex.synchronize { @tools.delete(name) }
      end

      # 白名单裁剪（M4.3-WP1 / #185 WP1）：allowed 含 "*" = 全量（现状口径），
      # 否则白名单外工具整体移除——工具面即生效面；装配侧与 spec 共用同一口径。
      def restrict_to(allowed : Array(String)) : Nil
        return if allowed.includes?("*")
        names.each do |name|
          unregister(name) unless allowed.includes?(name)
        end
      end

      def find(name : String) : Tool?
        @mutex.synchronize { @tools[name]? }
      end

      def names : Array(String)
        @mutex.synchronize { @tools.keys }
      end

      # 工具面描述（进 agent system prompt；M0-WP6b skills 同款输出格式）
      def describe : String
        @mutex.synchronize do
          @tools.values.map { |tool| "- #{tool.name} (risk:#{tool.risk} replay:#{tool.replay}): #{tool.description}" }.join("\n")
        end
      end

      # 日志脱敏（A9）：args 中的敏感字段值替换为 [REDACTED]
      def self.redact(args : JSON::Any) : String
        obj = args.as_h?
        return args.to_s unless obj
        cleaned = obj.map do |key, value|
          value = JSON::Any.new("[REDACTED]") if SENSITIVE_KEYS.includes?(key.downcase)
          {key, value}
        end.to_h
        JSON::Any.new(cleaned).to_json
      rescue ::Exception
        "[UNPARSABLE]"
      end

      # query / url 也脱敏（M7.6-WP4 #484）：`web.search` 的搜索词与 `web.fetch`
      # 的完整 URL（含 path 与 query）属于「不得进日志」的隐私内容
      # （web-search-fetch.md §10/§13），而 Executor 的 args= 行会原样打印参数
      # ——不在这里拦就会写进 INFO 日志。
      SENSITIVE_KEYS = %w[password secret token api_key refresh_token query url]
    end
  end
end
