require "digest/sha256"
require "set"
require "../../agents/skills/index"
require "../../agents/skills/review"

# 后台技能沉淀 review 的 gateway 装配（M7.4-WP3，#446；契约
# skill-sedimentation.md §6/§7/§8）。
#
# 三件事在这里，而不是在 `Agents::Skills::Review` 里：
# - **触发**：每会话计数、间隔、单会话串行（in-flight 去重）；
# - **准入**：后台自动写一律经 `@approvals` 人工批准，前台明确要求才直写；
# - **落盘**：复用 `skills.manage` 工具（审计 + ledger + 原子提交），
#   review 自身不碰文件系统，因此「提了什么」与「最后写了什么」两段可分别审计。
#
# 开关走 ENV 而不是配置树：本卡 scope 不含 `src/platform/config/`，配置化
# 登记为 E 项（见 issue #446 的落地注）。默认**关闭**——每次 review 都要多调
# 一次 provider，属于未声明的 token 成本，不能让升级悄悄加价。
module Sebas
  module Platform
    module CLI
      module GatewaySkillReview
        Log = Sebas::Log.for("gateway.skill_review")

        REVIEW_ENV       = "SEBAS_SKILLS_REVIEW"
        REVIEW_EVERY_ENV = "SEBAS_SKILLS_REVIEW_EVERY"
        # 前台明确要求写入的措辞（契约 §6「前台明确要求」）。
        FOREGROUND_HINT            = /保存为技能|存成技能|沉淀成技能|写成技能|save (?:this |it )?(?:as|into) a skill/i
        APPROVAL_TIMEOUT           = 600
        REVIEW_TRANSCRIPT_MESSAGES =  20

        # 技能索引变更通知（M7.4-WP3 验收 4）：同一会话只在索引真的变了之后
        # 提示一次；未变时返回空串，保证连续 turn 的 prompt 前缀逐字节相同。
        private def skill_index_notice(session_key : String, index : String,
                                       names : Array(String)) : String
          seen = skill_index_seen
          digest = ::Digest::SHA256.hexdigest(index)
          previous = seen[session_key]?
          seen[session_key] = {digest, names.to_set}
          return "" if previous.nil? || previous[0] == digest

          added = names.reject { |name| previous[1].includes?(name) }
          added.sort!
          return "技能索引已更新；需要正文时调用 `skills.view`。" if added.empty?

          "技能索引已更新（新增：#{added.join(", ")}）。需要正文时调用 `skills.view`。"
        end

        # turn 结束后的沉淀入口。只在 review 真的可能跑起来时才付出成本：
        # 关闭时直接返回，连 transcript 都不拼。
        private def after_turn_skill_review(session_key : String, agent_name : String,
                                            agent : Config::AgentConfig) : Nil
          reviewer = skill_reviewer
          return unless reviewer.enabled?

          # turn 已落库：直接从转写取尾部，避免把整段历史再复制一遍。
          rows = @store.transcripts(session_key)
          transcript = review_transcript(rows.map(&.content))
          return if transcript.empty?

          foreground = foreground_skill_request?(rows)
          turns = (skill_review_turns[session_key]? || 0) + 1
          skill_review_turns[session_key] = turns
          return unless foreground || reviewer.due?(turns)
          skill_review_turns[session_key] = 0
          return if skill_review_inflight.includes?(session_key)

          request = ::Sebas::Agents::Skills::Review::Request.new(
            session_key: session_key,
            agent_name: agent_name,
            transcript: transcript,
            index: skills_library.index(agent.skills),
            foreground: foreground
          )
          skill_review_inflight << session_key
          spawn do
            run_skill_review(reviewer, request)
          rescue ex : ::Exception
            Log.warn(exception: ex) { "skill review crashed (session=#{session_key})" }
          ensure
            skill_review_inflight.delete(session_key)
          end
        end

        # 真正跑一次 review：解析失败/无候选都只是「这一轮没有沉淀」，
        # 绝不上抛打断 turn（调用方还在 Fiber 里，但 resume 路径同样安全）。
        private def run_skill_review(reviewer : ::Sebas::Agents::Skills::Review,
                                     request : ::Sebas::Agents::Skills::Review::Request) : Nil
          outcome = reviewer.review(request)
          if error = outcome.error
            Log.warn { "skill review skipped: #{error}" }
            return
          end
          return if outcome.empty?

          if request.foreground
            apply_skill_review(request, outcome)
            return
          end

          summary = outcome.operations.map { |op| "#{op.op} #{op.name}" }.join("; ")
          decision = @approvals.request(
            "skills.manage",
            "后台技能沉淀：#{summary}",
            "skill-review:#{request.session_key}",
            unattended: false,
            mode: "manual",
            timeout_seconds: APPROVAL_TIMEOUT
          )
          if decision.approved
            apply_skill_review(request, outcome)
          else
            Log.info { "skill review rejected: #{decision.reason}" }
          end
        end

        private def apply_skill_review(request : ::Sebas::Agents::Skills::Review::Request,
                                       outcome : ::Sebas::Agents::Skills::Review::Outcome) : Nil
          root = @skills_root
          if root.nil?
            Log.warn { "skill review cannot apply: skills library unavailable" }
            return
          end

          operations = outcome.operations.map do |op|
            {"op" => op.op, "name" => op.name, "description" => op.description, "body" => op.body}
          end
          args = ::JSON.parse({"operations" => operations}.to_json)
          ctx = ::Sebas::Tools::ToolContext.new(
            session_key: request.session_key,
            account_id: "skill-review",
            event_id: "skill-review:#{request.session_key}",
            store: @store
          )
          result = ::Sebas::Tools::SkillsManageTool.new(root.to_s).run(args, ctx)
          if result.ok?
            Log.info { "skill review applied: #{result.output}" }
          else
            Log.warn { "skill review write failed: #{result.error}" }
          end
        end

        private def foreground_skill_request?(rows : Array(::Sebas::Platform::Store::TranscriptRow)) : Bool
          last_user = rows.reverse.find { |row| row.role == "user" }
          return false if last_user.nil?

          FOREGROUND_HINT.matches?(last_user.content)
        end

        # 只保留尾部（模型上下文有限，review 也不需要完整历史）。
        private def review_transcript(contents : Array(String)) : Array(String)
          tail = contents.size > REVIEW_TRANSCRIPT_MESSAGES ? contents[-REVIEW_TRANSCRIPT_MESSAGES..] : contents
          tail.reject(&.strip.empty?)
        end

        private def skill_reviewer : ::Sebas::Agents::Skills::Review
          provider_for = ->(agent_id : String) { compaction_provider(agent_id) }
          @skill_reviewer ||= ::Sebas::Agents::Skills::Review.new(skill_review_config, provider_for)
        end

        # review 用与压缩同一条取 provider 的口径：按 agent 取它绑定的 provider。
        private def compaction_provider(agent_id : String) : ::Sebas::Providers::Provider
          agent = @config.agents[agent_id]?
          raise "skill review: unknown agent '#{agent_id}'" if agent.nil?

          @providers.for_agent(agent_id) { @provider_factory.call(agent, nil) }
        end

        # `SEBAS_SKILLS_REVIEW`：`off`/`0`/未设 = 关闭；`on` = 每 N 轮（默认 5）；
        # 正整数 = 每 N 轮。`SEBAS_SKILLS_REVIEW_EVERY` 只在开关写 `on` 时生效。
        private def skill_review_config : ::Sebas::Agents::Skills::Review::Config
          raw = ENV[REVIEW_ENV]?.to_s.strip.downcase
          return ::Sebas::Agents::Skills::Review::Config.new if raw.empty? || raw == "off" || raw == "0"

          every = if value = raw.to_i?
                    value
                  else
                    ENV[REVIEW_EVERY_ENV]?.try(&.to_i?) || ::Sebas::Agents::Skills::Review::DEFAULT_EVERY_TURNS
                  end
          every = 1 if every <= 0
          ::Sebas::Agents::Skills::Review::Config.new(enabled: true, every_turns: every)
        end

        private def skill_review_turns : Hash(String, Int32)
          @skill_review_turns ||= {} of String => Int32
        end

        private def skill_review_inflight : Set(String)
          @skill_review_inflight ||= Set(String).new
        end

        private def skill_index_seen : Hash(String, Tuple(String, Set(String)))
          @skill_index_seen ||= {} of String => Tuple(String, Set(String))
        end
      end
    end
  end
end
