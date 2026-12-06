require "log"
require "./skills"
require "../../log"

# 技能库（M7.4-WP1，#447；契约 skill-sedimentation.md §4.1/§4.3）：
# 把 loader 的三个纯函数（发现 / 校验 / 渲染）收敛成一个「按 Agent 视距取文本」
# 的组件，供 `Gateway#agent_turn` 与 `handle_fork_command` 共用同一条生产路径。
#
# 设计取舍：
# - **不缓存**。技能目录是热更新的（`<SEBAS_HOME>/skills/`，用户可直接改文件），
#   每个 turn 重新扫描一次即可保证「改了下次生效」，代价是每个 turn 一次目录
#   遍历 + 每技能一次读文件；技能库规模远小于一次 LLM 请求的开销。
#   若未来技能库变大，缓存必须按目录 mtime 失效，不能按进程生命周期。
# - **失败转值**：目录不存在 = 空库（不是错误，契约允许没装技能）；读盘异常
#   与坏 SKILL.md 记 WARN 后跳过，绝不让技能库问题打断 turn。
module Sebas
  module Agents
    module Skills
      class Library
        Log = Sebas::Log.for("agents.skills")

        getter root : Path

        def initialize(root : String | Path)
          @root = Path[root]
        end

        # 当前库内全部合法技能（坏文件已在 loader 层转成错误被丢弃）。
        def skills : Array(Skill)
          loaded, errors = Skills.load_dir(@root)
          errors.each do |error|
            Log.warn { "skill skipped (#{error.path}): #{error.message}" }
          end
          loaded
        end

        # 渲染进入 system prompt 的技能面。
        # allowlist（AgentConfig.skills）：nil = 全集；非空 = 只注入指定名称；
        # 空数组 = 显式关闭注入（与 nil 不同，契约 §4.3「非空表示只注入指定名称」，
        # 但 `skills: []` 在 YAML 里就是一个明确的「一个都不要」）。
        # role（角色卡）：fork 分身按 role 过滤；主 turn 传 nil。
        def render(allowlist : Array(String)? = nil, role : String? = nil) : String
          Skills.render(skills, role: role, allowlist: allowlist)
        end
      end
    end
  end
end
