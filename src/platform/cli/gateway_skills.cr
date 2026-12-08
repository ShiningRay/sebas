require "../../agents/skills/library"
require "../config/paths"        # HomeResolver：技能库根与应用根同源解析（契约 §4.1）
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

        # 技能工具面装配（M7.4-WP2 #445）：库根与注入面同源——读写的必须是
        # 同一个目录，否则「Agent 看到的技能」和 `skills.manage` 改的技能可能
        # 是两个目录，事故时无法解释。放这里而不是 dispatch，是因为 dispatch
        # 已到 400 行体量线。
        private def register_skills_face(registry : Tools::Registry) : Tools::Registry
          Tools.register_skills_tools(registry, @skills_root)
          registry
        end

        # 技能库实例：根已在构造期解析（resolve_skills_root）。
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

        # turn 的 system prompt 组装（M4.3-WP1 工具协议 + M7.4-WP1 技能面）：
        # 技能正文在前、工具协议在后——技能是知识面、工具是能力面，模型先读
        # 「怎么做」再读「能用什么」。前台会话最后追加转介建议（M4.3-WP3）。
        private def turn_system_prompt(registry : Tools::Registry, agent_name : String,
                                       agent : Config::AgentConfig, front_desk : Bool,
                                       session_key : String) : String
          skills_text = agent_skills_text(agent_name, agent, session_key)
          system_text = tool_protocol_prompt(registry)
          system_text = skills_text + "\n\n" + system_text unless skills_text.empty?
          system_text += "\n\n" + ::Sebas::Agents::Reception.referral_prompt if front_desk
          system_text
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
      end
    end
  end
end
