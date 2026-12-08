require "log"
require "./index"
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
# - **根目录不可用时不做第二事实源**：解析不出 `<SEBAS_HOME>` 时是「没有技能库」
#   （`root = nil`），而不是退回另一个目录——退回会让「同一台机器上有几个技能库」
#   变成取决于哪条路径先失败，运维无法从现象反推配置。空库是可解释的，
#   第二事实源不可解释。
module Sebas
  module Agents
    module Skills
      class Library
        Log = Sebas::Log.for("agents.skills")

        # 技能库根；nil 表示根不可解析（见类注释第三个取舍）。
        getter root : Path?

        def initialize(root : String | Path)
          @root = Path[root]
        end

        # 根不可解析的库：恒空，`render` 恒空串。
        def self.unavailable : Library
          new(nil)
        end

        private def initialize(@root : Path?)
        end

        # 当前库内全部合法技能（坏文件已在 loader 层转成错误被丢弃）。
        def skills : Array(Skill)
          dir = @root
          return [] of Skill if dir.nil?

          loaded, errors = Skills.load_dir(dir)
          errors.each do |error|
            Log.warn { "skill skipped (#{error.path}): #{error.message}" }
          end
          loaded
        end

        # 渲染进入 system prompt 的技能面。
        #
        # allowlist（AgentConfig.skills）：nil = 该视距的全集；非空 = 只注入指定
        # 名称；空数组 = 显式关闭注入（`skills: []` 在 YAML 里就是「一个都不要」，
        # 与省略字段的 nil 不是一回事）。
        #
        # 角色卡隔离（契约 §4.3）：`role` 为 nil 时只注入**通用技能**
        # （`role` 字段为空的那些）——带 `role:` 的技能是给对应 fork 分身的
        # 角色卡，注入主 turn 等于把分身专用提示词塞进主 agent 的上文。
        # `role` 非 nil 时注入通用技能 + 与该角色匹配的角色卡。
        def render(allowlist : Array(String)? = nil, role : String? = nil) : String
          Skills.render(visible(allowlist, role))
        end

        # 渐进式披露（M7.4-WP3 #446）：system prompt 只放紧凑索引，
        # 正文与 references 由 `skills.view` 按需读取。
        def index(allowlist : Array(String)? = nil, role : String? = nil) : String
          Skills::Index.render(visible(allowlist, role))
        end

        def index_digest(allowlist : Array(String)? = nil, role : String? = nil) : String
          Skills::Index.digest(visible(allowlist, role))
        end

        # 当前视距内可见的技能（allowlist + 角色卡隔离规则）。
        def visible(allowlist : Array(String)? = nil, role : String? = nil) : Array(Skill)
          pool = apply_allowlist(skills, allowlist)
          pool.select { |skill| skill.role.nil? || (!role.nil? && skill.role == role) }
        end

        private def apply_allowlist(pool : Array(Skill), allowlist : Array(String)?) : Array(Skill)
          return pool if allowlist.nil?

          pool.select { |skill| allowlist.includes?(skill.name) }
        end
      end
    end
  end
end
