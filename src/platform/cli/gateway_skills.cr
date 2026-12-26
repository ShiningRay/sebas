require "../../agents/skills/library"
require "../../agents/memory/injection"
require "../../agents/identity_prompt"
require "../../agents/agent_roster"
require "../config/paths"        # HomeResolver：技能库根与应用根同源解析（契约 §4.1）
require "../config/reload"       # Config::CURRENT：每 turn 配置快照（§11.2④）
require "./gateway_skill_review" # 后台沉淀 review（M7.4-WP3 #446）

# Gateway 技能库装配（M7.4-WP1，#447；契约 skill-sedimentation.md §4）。
#
# 从 GatewayDispatch 抽出：本文件只负责「技能从哪来、按谁的口径注入」，
# dispatch 负责「什么时候注入」。拆开是因为 dispatch 已到 400 行体量上限，
# 而技能面本身是一段自足逻辑（根解析 / allowlist / 角色过滤 / system prompt 组装）。
#
# 由 Gateway include，方法直接访问宿主的 @skills_root / @config。
module Sebas
  module Platform
    module CLI
      module GatewaySkills
        Log = Sebas::Log.for("gateway")

        # 技能库根解析（契约 §4.1）：`<SEBAS_HOME>/skills/`。复用 CLI 同一个纯函数
        # `HomeResolver`，不另写一套路径猜测（`~` 展开、相对值按启动 CWD 绝对化、
        # 未设置回落 `~/.sebas`）。
        #
        # **必须由调用方在启动期调用一次**（Gateway#initialize），不要在 turn 里
        # 每次重读 ENV：那会让「改了 SEBAS_HOME 但没重启」在同一个进程内出现两个
        # 技能库，与 data_dir/vault 的启动期固定口径不一致。
        #
        # 注意**时序**：CLI 在 `PathContext.resolve` 之后才 `Env.load_path` 注入
        # `.env`，所以本方法读到的是「进程 ENV + .env」合并后的最终值。调用方若在
        # 注入 `.env` 之前调用，会得到与 `PathContext#home` 不同的根——生产入口
        # `sebas gateway` 的顺序是正确的（load_path → Gateway.new）。
        #
        # 解析失败返回 nil（= 没有技能库），**不**退回别的目录：技能库是可选内容，
        # 不能因为它把 gateway 拖死；但「退到第二处」会让运维无法从现象反推配置
        # （同一个 `SEBAS_HOME` 写错，有的机器空、有的机器还能读到旧库）。空库可解释，
        # 第二事实源不可解释。失败留 WARN，便于发现「技能没生效」。
        private def resolve_skills_root : Path?
          home = ::Sebas::Platform::Config::HomeResolver.resolve_home(
            ENV["SEBAS_HOME"]?,
            ::Sebas::Platform::Config::HomeResolver.platform_home_dir,
            Path[Dir.current])
          ::Sebas::Agents::Skills.root(home)
        rescue ex : ::Sebas::Platform::Config::ConfigError
          Log.warn { "skills library disabled: cannot resolve SEBAS_HOME (#{ex.message})" }
          nil
        end

        # 技能库实例：根已在构造期解析（resolve_skills_root）。装配由
        # `Tools::Face#build` 统一做（#714）——读写的必须是同一个根，
        # 它与注入面同源的理由写在那里。
        private def skills_library : ::Sebas::Agents::Skills::Library
          case root = @skills_root
          when Path then ::Sebas::Agents::Skills::Library.new(root)
          else           ::Sebas::Agents::Skills::Library.unavailable
          end
        end

        # 显式技能库根（**覆盖**入口）：默认根已按契约解析，只有需要绕开
        # SEBAS_HOME（测试、或未来按 profile 分库）时才调用。
        def use_default_skills_root(home : String | Path) : Nil
          @skills_root = ::Sebas::Agents::Skills.root(home)
        end

        # 主 turn 的技能注入文本：Agent allowlist（AgentConfig.skills）生效，
        # 且**只注入通用技能**——带 `role:` 的是 fork 角色卡，不进主 turn。
        # allowlist 里写了库里没有的名字时 WARN（配置笔误不该静默成
        # 「这个 agent 没有技能」）。
        # 注入的是**索引**而不是正文（M7.4-WP3 #446 渐进式披露）：正文与
        # references 由 `skills.view` 按需读取。索引变化时在本条消息前加一行
        # 变更通知；通知只出现一次，其余 turn 与上一 turn 的索引字节相同，
        # 不会把 provider 的 prompt cache 打成全 miss。
        private def agent_skills_text(agent_name : String, agent : Config::AgentConfig,
                                      session_key : String) : String
          library = skills_library
          index = library.index(agent.skills)
          warn_missing_skills(agent_name, agent.skills)
          names = library.visible(agent.skills).map(&.name)
          notice = skill_index_notice(session_key, index, names)
          notice.empty? ? index : notice + "\n\n" + index
        end

        # turn 的 system prompt 组装（M11.8-WP1 #1215 身份块 + M11.3-WP2 #957 记忆注入 +
        # M4.3-WP1 工具协议 + M7.4-WP1 技能面）：身份块在最前，其后三层记忆
        # （SOUL → MEMORY → USER）、技能正文/索引、工具协议——技能是知识面、工具是
        # 能力面，模型先读「怎么做」再读「能用什么」。前台会话最后追加转介建议
        # （M4.3-WP3）。身份块与记忆注入开关完全解耦；两者都关闭或对应段皆空时
        # 与本期之前逐字节一致（E7）。
        private def turn_system_prompt(registry : Tools::Registry, agent_name : String,
                                       agent : Config::AgentConfig, front_desk : Bool,
                                       session_key : String, config : Config::Config) : String
          parts = [] of String
          identity_text = identity_injection_text(agent_name, agent, session_key, config)
          parts << identity_text unless identity_text.empty?
          memory_text = memory_injection_text(agent_name, config)
          parts << memory_text unless memory_text.empty?
          skills_text = agent_skills_text(agent_name, agent, session_key)
          parts << skills_text unless skills_text.empty?
          parts << tool_protocol_prompt(registry)
          # 名册段（M12.4-WP3 #1050）：仅当生效工具面含 agents.list 时注入；
          # 数据源是 turn 起始的配置快照（不重新读 Config::CURRENT）。
          if registry.find("agents.list")
            roster_text = ::Sebas::Agents::AgentRoster.prompt(config.agents)
            parts << roster_text unless roster_text.empty?
          end
          parts << ::Sebas::Agents::Reception.referral_prompt if front_desk
          drops_text = inbound_drops_prompt(session_key)
          parts << drops_text unless drops_text.empty?
          parts.join("\n\n")
        end

        # 身份块注入（M11.8-WP1 #1215，契约 agent-identity-prompt.md §6）：
        # 开关关闭直接返回空串（不解析 provider、不读时钟）；开启时按本次配置
        # 快照与生效 Resolution 组装，渠道取会话键来源渠道类型（有值才出现）。
        private def identity_injection_text(agent_name : String, agent : Config::AgentConfig,
                                            session_key : String,
                                            config : Config::Config = Config::CURRENT.get) : String
          settings = ::Sebas::Agents::Identity::Settings.resolve(config, agent_name)
          return "" unless settings.inject.enabled
          resolution = ::Sebas::Agents::IdentityPrompt.resolution_for(config, agent)
          facts = ::Sebas::Agents::IdentityFacts.from_config(
            agent, resolution,
            agent_id: agent_name,
            channel: ::Sebas::Agents::IdentityPrompt.channel_from_session_key(session_key),
            time: settings.inject.time,
          )
          ::Sebas::Agents::IdentityPrompt.build(facts)
        rescue ex : ::Exception
          Log.warn { "identity injection skipped for agent #{agent_name}: #{ex.class.name}" }
          ""
        end

        # 三层记忆启动注入（M11.3-WP2 #957，契约 agent-memory-layers.md §4.2）：
        # 每 turn 读一次父 agent 的 SOUL / MEMORY / USER 并组装；注入文本不写
        # transcript、不进日志。配置与文件均按当前 turn 重新读取（手改下一 turn 生效）。
        private def memory_injection_text(agent_name : String,
                                          config : Config::Config = Config::CURRENT.get) : String
          inject = ::Sebas::Agents::Memory::Settings.resolve(config, agent_name).inject
          return "" unless inject.enabled
          agent_dir = @agent_registry.root / agent_name
          ::Sebas::Agents::Memory::Injection.for_agent(agent_dir, inject)
        end

        # fork 分身的技能注入文本：Agent allowlist + role 过滤（契约 §4.3：
        # fork role 只得到通用技能与匹配该角色的角色卡）。
        private def fork_skills_text(agent : Config::AgentConfig, role : String?) : String
          skills_library.index(agent.skills, role: role)
        end

        private def warn_missing_skills(agent_name : String, allowlist : Array(String)?) : Nil
          return if allowlist.nil? || allowlist.empty?
          available = skills_library.skills.map(&.name).to_set
          (allowlist.reject { |name| available.includes?(name) }).each do |name|
            Log.warn { "agents.#{agent_name}.skills references unknown skill '#{name}'" }
          end
        end

        # 工具协议提示（M4.3-WP1）：可用工具清单 + fenced JSON 调用格式——
        # 模型据此发起工具调用（新会话无工具知识则循环永不触发）。从 gateway_dispatch.cr
        # 移入本模块：该文件 400 行体量纪律无余量，turn_system_prompt 亦在本模块。
        private def tool_protocol_prompt(registry : Tools::Registry) : String
          parts = tool_protocol_parts(registry)
          [parts[:system], parts[:approval], parts[:security]].join("\n\n")
        end

        # WP3：按空行边界拆为三段，宿主强制段 system/approval/security 可分别表达，
        # "\n\n".join 后与既有 tool_protocol_prompt 逐字节一致。
        private def tool_protocol_parts(registry : Tools::Registry) : NamedTuple(system: String, approval: String, security: String)
          system_text = String.build do |io|
            io << "You can call tools. Available tools:\n"
            io << registry.describe
          end
          approval_text = String.build do |io|
            io << "To call a tool, respond with exactly one fenced JSON block:\n"
            io << "```json\n{\"tool\": \"<name>\", \"args\": {<parameters>}}\n```\n"
            io << "The tool result will be provided in the next message. Respond without such a block to give your final answer. Note: string values must not contain ``` sequences.\n"
            io << "Your final answer is delivered automatically to the current conversation (its channel/account/peer source is shown in the message). " \
                  "Do not call message.send to reply to the current conversation; use message.send only for a different peer or account."
          end
          security_text =
            "Only the tools listed above exist in this session. Do not claim, request, or attempt to call any tool that is not listed " \
            "(for example, there is no shell/bash/terminal unless it is listed above). When asked about your capabilities, answer strictly from this list. " \
            "Never use native tool/function calling; use only the fenced JSON protocol described here. " \
            "If you need a capability that is not listed, say so instead of attempting to call it. " \
            "Never claim that a tool ran, quote a tool result, or report success, counts, IDs or scores unless the result actually appears " \
            "in a tool result message; to verify or execute something now, emit the fenced JSON block and wait for its result. " \
            "If no tool result arrived, say the tool was not executed instead of fabricating a result."
          {system: system_text, approval: approval_text, security: security_text}
        end
      end
    end
  end
end
