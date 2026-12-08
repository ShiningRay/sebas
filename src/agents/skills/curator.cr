require "json"
require "file_utils"
require "log"
require "./skills"
require "./usage"
require "./manage_paths"
require "./manage_limits"
require "./manage_render"

# 技能生命周期治理（M7.4-WP4，#444；契约 skill-sedimentation.md §8、§9）。
#
# 与 `Manage` 的分工：
# - `Manager` 是**执行器**：谁有权改、怎么改、路径怎么守。
# - `Curator` 是**决策器**：哪些该 stale、哪些该 archive、pin 怎么拦住自动归档。
#
# 分开的理由是决策会被反复调阈值（「多久算长期未用」），而执行器的手续
# （原子写、rollback、ledger）不该跟着抖动。
#
# 核心口径（§8）：
# - `pin` 只影响自动归档，**不阻止**显式编辑；`lock` 拒绝一切 Agent 写。
# - `archive` 只移动目录，不删除；`restore` 必须校验目标不存在。
# - sidecar 损坏 → 「无 usage 证据」→ **不自动归档**（fail-open 到「不动手」）。
# - LLM 合并/去重默认关闭。
module Sebas
  module Agents
    module Skills
      # 治理动作的结果（restore/archive 回执）。
      record CuratorResult, ok : Bool, skill : String, detail : String

      class Curator
        include ManagePaths # 库根与 reparse 守卫：restore 也是往库里搬内容，同样要守
        include ManageLimits

        Log = Sebas::Log.for("agents.skills.curator")

        # 默认阈值：90 天无活动即候选 stale。可配置是为了让不同部署自行决定
        # 「长期」的含义，而不是把某个数字硬编码成全局真理。
        DEFAULT_STALE_AFTER_SECONDS = 90 * 24 * 60 * 60

        getter root : Path

        def initialize(root : String | Path, @stale_after : Int64 = DEFAULT_STALE_AFTER_SECONDS.to_i64)
          @root = Path[root]
        end

        # 自动归档候选：有 usage 证据、且最后活动早于阈值、且**未 pin**。
        #
        # 关键的一条：**没有 usage 条目不算候选**。缺证据 ≠ 未使用——可能是
        # sidecar 坏了、被删了、或技能刚创建还没被记录过。把它当「长期未用」
        # 会导致一次 sidecar 损坏就批量归档正常技能（§8 明令禁止）。
        def stale_candidates(now : Time = ::Time.utc) : Array(String)
          skills, _errors = Skills.load_dir(@root)
          usage = UsageStore.new(@root).all
          cutoff = now - @stale_after.seconds

          skills.select do |skill|
            next false if skill.locked # 锁定的不动（保守：lock 表示「别碰」）
            next false if pinned?(skill)
            stats = usage[skill.name]?
            next false if stats.nil? # 无证据 = 不归档
            last = stats.last_activity_instant
            next false if last.nil? # 有时间戳但解析不出，同样按「没证据」处理
            last < cutoff
          end.map(&.name).sort!
        end

        # 显式归档（人工或 Agent 触发，非自动）。复用 Manager 的守卫：
        # 名称合法、未锁定、目标不存在。
        def archive(name : String, actor : String) : CuratorResult
          manager = Manager.new(@root)
          manager.commit([Op.new(op: "archive", name: name)], actor)
          CuratorResult.new(true, name, "archived to #{Manager::ARCHIVE_DIR}/#{name}")
        rescue ex : ::Exception
          CuratorResult.new(false, name, ex.message || "archive failed")
        end

        # 恢复：从 `.archive/<name>/` 搬回库根。
        #
        # §9「恢复必须校验目标不存在，避免覆盖新技能」——即归档期间用户可能
        # 已经建了同名新技能，此时绝不能覆盖。
        def restore(name : String, actor : String) : CuratorResult
          if error = Skills.name_error(name)
            return CuratorResult.new(false, name, "invalid skill name: #{error}")
          end
          source = @root / Manager::ARCHIVE_DIR / name
          target = @root / name
          # 库根与 reparse 守卫（终验 blocker）：`.archive` 若被换成指向库外的
          # 链接，restore 会把库外内容搬进活跃技能库——这是"从库外注入"的
          # 直接通道，必须与 Manager#archive 同一口径拒绝。实测未加守卫时
          # 库外 description: INJECTED 的技能真被 load_dir 扫了进去。
          assert_within_root(source)
          assert_within_root(target)
          unless Dir.exists?(source)
            return CuratorResult.new(false, name, "no archived skill '#{name}'")
          end
          if Dir.exists?(target) || File.exists?(target)
            return CuratorResult.new(false, name,
              "target '#{name}' already exists; refusing to overwrite")
          end
          # 恢复回来的内容也得是合法技能，否则等于把坏数据塞回活跃集
          skill_file = source / "SKILL.md"
          unless File.file?(skill_file)
            return CuratorResult.new(false, name, "archived copy has no SKILL.md")
          end
          parsed = Skills.parse(skill_file, expected_name: name)
          if parsed.is_a?(SkillError)
            return CuratorResult.new(false, name, "archived copy is invalid: #{parsed.message}")
          end

          FileUtils.mv(source.to_s, target.to_s)
          ledger(actor, "restore", name, "restored from #{Manager::ARCHIVE_DIR}/#{name}")
          CuratorResult.new(true, name, "restored from #{Manager::ARCHIVE_DIR}/#{name}")
        rescue ex : ::Exception
          CuratorResult.new(false, name, ex.message || "restore failed")
        end

        # 已归档技能清单（扫 `.archive/` 下的目录，只认有 SKILL.md 的）。
        def archived : Array(String)
          dir = @root / Manager::ARCHIVE_DIR
          return [] of String unless Dir.exists?(dir)
          Dir.children(dir)
            .select { |name| Dir.exists?(dir / name) && File.file?(dir / name / "SKILL.md") }
            .sort!
        end

        # LLM 合并/去重：契约 §8 明令**默认关闭**。这里不留「预留开关但没实现」
        # 的空函数，而是明确返回 false 并说明原因——将来真要开，也得先有
        # 显式的开关与审批，不能靠改一个默认值悄悄打开。
        def llm_merge_enabled? : Bool
          false
        end

        # pin：frontmatter `pin: true` 表示「别自动归档」。
        # 与 lock 不同：pin 不阻止显式编辑（§9）。
        private def pinned?(skill : Skill) : Bool
          raw = File.read(skill.path)
          return false unless raw.starts_with?("---")
          closed = raw.index("---", 3)
          return false unless closed
          meta = YAML.parse(raw[3...closed]).as_h?
          return false if meta.nil?
          meta["pin"]?.try(&.as_bool?) || false
        rescue
          false # 读不出来就当没 pin：pin 是「别动」的保护，读失败时保守不归档的
          # 逻辑由 stale_candidates 的 usage 检查兜住
        end

        private def ledger(actor : String, action : String, name : String, detail : String) : Nil
          Dir.mkdir_p(@root)
          entry = {
            "at"     => ::Time.utc.to_rfc3339,
            "actor"  => actor,
            "action" => action,
            "skills" => name,
            "detail" => detail,
          }.to_json
          File.open(@root / Manager::LEDGER_FILE, "a", &.puts(entry))
        rescue ex : ::Exception
          Log.warn(exception: ex) { "skills ledger append failed (action=#{action})" }
        end
      end
    end
  end
end
