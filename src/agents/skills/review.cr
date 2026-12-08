require "json"
require "./skills"
require "../../providers/providers"
require "../../log"

# 后台技能沉淀 review（M7.4-WP3，#446；契约 skill-sedimentation.md §6/§7/§9）。
#
# 一次 turn 结束后，可能值得沉淀的东西只有四类：用户的纠正、可复用的流程、
# 有效的排障路径、旧技能与实际经验的缺口。明确排除：一次性任务叙事、
# 瞬时环境故障、未验证的尝试、任何凭据或隐私信息——把这些写成技能，技能库
# 会在几个星期内变成一部写满偶然事实的日记，反而降低后续 turn 的信噪比。
#
# 本类只做两件事：组装 review 的 prompt，解析 review 的输出。真正落盘由
# gateway 侧走 `skills.manage`（审批 + 审计 + ledger），本类不碰文件系统——
# 这样「review 提了什么」与「库里最终有什么」永远是两段可分别审计的事实。
module Sebas
  module Agents
    module Skills
      class Review
        Log = Sebas::Log.for("agents.skills.review")

        DEFAULT_EVERY_TURNS     =      5
        DEFAULT_MAX_INPUT_CHARS = 24_000
        MAX_OPS                 =      6
        OPERATIONS              = %w[create patch]

        SYSTEM_PROMPT = <<-PROMPT
                    你是 Sebas 的技能沉淀审查器（技能库维护者）。上一轮对话刚结束，你要判断其中是否有**值得长期复用**的经验，
          并输出技能库操作。只输出 JSON，不要解释。

          值得沉淀（四类）：
          1. 用户对你做法的纠正（"不是这样，应该……"）；
          2. 可复用的多步流程（下次遇到同类任务可以直接照做）；
          3. 有效的排障路径（某个症状 → 定位手段 → 修复动作）；
          4. 既有技能与实际经验的缺口（技能写着 A，实际必须做 B）。

          明确排除：一次性任务叙事、瞬时环境故障（网络抖动、CI 偶发）、未验证的尝试、
          任何凭据/密钥/隐私数据、只对当前会话成立的临时事实。

          更新优先级（从高到低；优先更新已经加载过的技能，再补既有同类技能，最后才新建）：
          1. 已加载的技能（`loaded` 列表里的名字）需要修正（op=patch）；
          2. 既有类级技能需要补一段（也走 op=patch，body 给完整正文）；
          3. references 里已有对应文件时写 references（body 里以 `references/` 开头）；
          4. 确实没有对应技能时才新建（op=create，新类级技能），名字用 [a-z0-9][a-z0-9._-]*。

          op=patch 时 body 必须是**完整正文**（整篇替换，不是增量补丁）；patch 会保留
          原 frontmatter 里未提及的字段。

          输出 JSON：{"operations":[{"op":"create|patch","name":"skill-name",
          "description":"一句话触发条件（仅 create/update）","body":"Markdown 正文","reason":"为什么值得沉淀"}]}
          没有值得沉淀的内容时输出 {"operations":[]}。最多 #{MAX_OPS} 条，宁缺毋滥。
          PROMPT

        # 触发配置。默认关闭：review 每次都要多调一次 provider，属于**未声明的
        # token 成本**，必须由部署方显式打开（`SEBAS_SKILLS_REVIEW`，见
        # gateway_skill_review.cr）。
        record Config, enabled : Bool = false,
          every_turns : Int32 = DEFAULT_EVERY_TURNS,
          max_input_chars : Int32 = DEFAULT_MAX_INPUT_CHARS,
          max_ops : Int32 = MAX_OPS do
          def active? : Bool
            enabled && every_turns > 0
          end
        end

        record Request, session_key : String,
          agent_name : String,
          transcript : Array(String),
          index : String,
          loaded : Array(String) = [] of String,
          foreground : Bool = false

        record Operation, op : String,
          name : String,
          description : String? = nil,
          body : String? = nil,
          reason : String? = nil

        record Outcome, operations : Array(Operation), raw : String, error : String? = nil do
          def ok? : Bool
            error.nil?
          end

          def empty? : Bool
            operations.empty?
          end
        end

        def initialize(@config : Config, @provider_for : String -> ::Sebas::Providers::Provider)
        end

        getter config : Config

        def enabled? : Bool
          @config.active?
        end

        # 每 N 轮触发一次：计数器由调用方按会话维护。
        def due?(turns_since_last : Int32) : Bool
          @config.active? && turns_since_last >= @config.every_turns
        end

        def prompt(request : Request) : Array(::Sebas::Providers::Message)
          [
            ::Sebas::Providers::Message.new("system", SYSTEM_PROMPT),
            ::Sebas::Providers::Message.new("user", user_prompt(request)),
          ]
        end

        def review(request : Request) : Outcome
          completion = @provider_for.call(request.agent_name).complete(prompt(request))
          if error = completion.error
            Log.warn { "skill review provider failed: #{error}" }
            return Outcome.new([] of Operation, "", error)
          end

          parse(completion.text)
        end

        # 解析 review 输出。任何形状问题都转成 `Outcome#error`，
        # 由调用方降级为「这一轮没有候选」——review 失败绝不能打断 turn。
        def parse(text : String) : Outcome
          object = ::JSON.parse(strip_fence(text)).as_h?
          if object.nil?
            return Outcome.new([] of Operation, text, "review 输出不是 JSON 对象")
          end
          raw_ops = object["operations"]?.try(&.as_a?)
          return Outcome.new([] of Operation, text, "review 输出缺少 operations 数组") if raw_ops.nil?

          operations = [] of Operation
          raw_ops.each do |entry|
            break if operations.size >= @config.max_ops
            if error = OperationError.new(entry).message
              Log.debug { "skill review skipped op: #{error}" }
              next
            end
            operations << normalize(entry)
          end
          Outcome.new(operations, text)
        rescue ex : ::JSON::ParseException
          Outcome.new([] of Operation, text, "review 输出不是合法 JSON: #{ex.message}")
        end

        private def normalize(entry : ::JSON::Any) : Operation
          Operation.new(
            op: entry["op"].as_s,
            name: entry["name"].as_s,
            description: optional(entry, "description"),
            body: optional(entry, "body"),
            reason: optional(entry, "reason")
          )
        end

        private def optional(entry : ::JSON::Any, key : String) : String?
          value = entry[key]?.try(&.as_s?)
          stripped = value.try(&.strip)
          return if stripped.nil? || stripped.empty?

          value
        end

        # 单条 op 的合法性判定：op 白名单、名字合法、必须有正文。
        private struct OperationError
          getter message : String?

          def initialize(entry : ::JSON::Any)
            @message = check(entry)
          end

          private def check(entry : ::JSON::Any) : String?
            object = entry.as_h?
            return "op 不是对象" if object.nil?

            op = entry["op"]?.try(&.as_s?) || return "缺 op"
            return "未知 op: #{op}" unless OPERATIONS.includes?(op)

            name = entry["name"]?.try(&.as_s?) || return "缺 name"
            if error = Skills.name_error(name)
              return error
            end

            body = entry["body"]?.try(&.as_s?)
            return "缺 body" if body.nil? || body.strip.empty?

            nil
          end
        end

        private def user_prompt(request : Request) : String
          transcript = request.transcript.reverse.join("\n")
          if transcript.size > @config.max_input_chars
            transcript = transcript[0, @config.max_input_chars]
          end
          loaded = request.loaded.empty? ? "(none)" : request.loaded.join(", ")
          String.build do |output|
            output << "会话：" << request.session_key << "\n"
            output << "模式：" << (request.foreground ? "用户明确要求保存" : "后台沉淀") << "\n"
            output << "已加载技能：" << loaded << "\n\n"
            output << "当前技能索引：\n"
            output << (request.index.strip.empty? ? "(empty)" : request.index) << "\n\n"
            output << "最近对话（旧→新）：\n" << transcript << "\n"
          end
        end

        private def strip_fence(text : String) : String
          trimmed = text.strip
          return trimmed unless trimmed.starts_with?("```")

          trimmed = trimmed.sub(/\A```[a-zA-Z]*\n/, "")
          trimmed.sub(/\n{0,2}```\z/, "")
        end
      end
    end
  end
end
