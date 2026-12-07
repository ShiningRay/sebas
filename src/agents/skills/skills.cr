require "log"
require "yaml"
require "../../log"

# SKILL.md 加载器（M0-WP6b，A7 升格为主要扩展通道）：
# skills 目录发现 → SKILL.md 解析（frontmatter: name/description/role + 正文指令）→
# 注入 agent system prompt。坏 SKILL.md 不崩进程——错误转值（B6 缓解）。
# M0-M2 的扩展需求由 SKILL.md 承接（design.md §14 排期依据）。
#
# M7.4-WP1（#447，契约 skill-sedimentation.md §4）：技能库模型收敛到此——
# 根目录固定 `<SEBAS_HOME>/skills/`（扁平 `skills/<name>/SKILL.md`），
# loader 补齐名称/frontmatter/正文/大小校验，`AgentConfig.skills` 作为 Agent
# allowlist 在渲染期过滤。校验失败一律转 SkillError 值，不抛异常。
module Sebas
  module Agents
    module Skills
      Log = Sebas::Log.for("agents.skills")

      # 名称约束（契约 §4.1）：小写字母、数字、连字符、点或下划线，必须以
      # 字母或数字开头，最长 64 字符。
      MAX_NAME_LENGTH = 64
      NAME_PATTERN    = /\A[a-z0-9][a-z0-9._-]*\z/

      # 单文件上限（契约 §5「限制大小」）：技能正文会整段进入 system prompt，
      # 无上限即等于允许技能库把上下文撑爆。64 KiB 足够放一份多步流程文档。
      MAX_SKILL_BYTES = 64 * 1024

      # role（M4.4-WP2 角色卡挂点）：frontmatter `role:` 声明该技能适用的
      # fork 角色名——fork role 参数与之匹配时该技能优先注入（角色卡）。
      # locked（M7.4-WP2 #445，契约 §9）：frontmatter `lock: true` 表示该技能
      # 对所有 Agent 写路径生效的锁定——manage 的任何写（含 archive）一律拒绝。
      # pin（§8，WP4 治理）只影响自动归档，不阻止显式编辑，两者语义不同。
      record Skill, name : String, description : String, instructions : String, path : String, role : String? = nil,
        locked : Bool = false
      record LoadedSkill, skill : Skill?
      record SkillError, path : String, message : String

      # frontmatter 无法解释（非 YAML 或顶层不是 mapping）：parse 把它转成
      # SkillError，不向调用方抛。
      class InvalidFrontmatter < ::Exception
      end

      # 技能库根目录（契约 §4.1）：`<SEBAS_HOME>/skills/`。调用方传 SEBAS_HOME
      # 的解析结果（Config::PathContext#home），不在此猜测主目录。
      def self.root(home : String | Path) : Path
        Path[home] / "skills"
      end

      # 名称合法性与原因（nil = 合法）。loader 与配置校验共用同一判据，
      # 避免「配置里写的名字 loader 不认」这种两套口径。
      def self.name_error(name : String) : String?
        return "name is empty" if name.empty?
        return "name too long (#{name.size} > #{MAX_NAME_LENGTH})" if name.size > MAX_NAME_LENGTH
        return "name must be [a-z0-9][a-z0-9._-]* (got '#{name}')" unless NAME_PATTERN.matches?(name)

        nil
      end

      def self.valid_name?(name : String) : Bool
        name_error(name).nil?
      end

      # 目录发现 + 解析：返回 (合法技能, 错误列表)——错误转值，不炸进程。
      # 每个条目独立校验，坏一条不影响同目录其他技能。
      def self.load_dir(skills_dir : String | Path) : Tuple(Array(Skill), Array(SkillError))
        skills = [] of Skill
        errors = [] of SkillError
        dir = Path[skills_dir]
        return {skills, errors} unless Dir.exists?(dir)
        Dir.children(dir).sort.each do |entry|
          path = dir / entry
          next unless File.directory?(path)
          skill_file = path / "SKILL.md"
          next unless File.exists?(skill_file)
          if error = directory_name_error(entry, skill_file)
            errors << error
            next
          end
          if error = size_error(skill_file)
            errors << error
            next
          end
          parse(skill_file, expected_name: entry).try do |parsed|
            if parsed.is_a?(Skill)
              skills << parsed
            elsif parsed.is_a?(SkillError)
              errors << parsed
            end
          end
        end
        {skills, errors}
      rescue ex : ::Exception
        {[] of Skill, [SkillError.new(Path[skills_dir].to_s, "skills dir unreadable: #{ex.message}")]}
      end

      # 目录名即技能名（契约 §4.1：`skills/<name>/SKILL.md`）：目录名本身不合法
      # 时整条拒绝——否则同一个库会出现「名字来自 frontmatter、路径来自目录」
      # 的两套事实源。
      private def self.directory_name_error(entry : String, skill_file : Path) : SkillError?
        return if valid_name?(entry)

        SkillError.new(skill_file.to_s, "directory name invalid: #{name_error(entry)}")
      end

      private def self.size_error(skill_file : Path) : SkillError?
        size = File.size(skill_file)
        return if size <= MAX_SKILL_BYTES

        SkillError.new(skill_file.to_s, "file too large (#{size} > #{MAX_SKILL_BYTES} bytes)")
      rescue ex : ::Exception
        SkillError.new(skill_file.to_s, "unreadable: #{ex.message}")
      end

      # 单文件解析：YAML frontmatter（--- 包围）+ 正文。role 为角色卡挂点。
      # expected_name（目录名）非空时校验与 frontmatter `name` 一致。
      def self.parse(path : Path, expected_name : String? = nil) : Skill | SkillError
        raw = File.read(path)
        if error = size_error(path)
          return error
        end
        name, description, instructions, role, locked = split_frontmatter(raw)
        return SkillError.new(path.to_s, "frontmatter missing or name empty") if name.nil? || name.strip.empty?

        name = name.strip
        if error = name_error(name)
          return SkillError.new(path.to_s, "invalid #{error}")
        end
        if expected_name && expected_name != name
          return SkillError.new(path.to_s, "directory name '#{expected_name}' does not match frontmatter name '#{name}'")
        end
        if description.nil? || description.strip.empty?
          return SkillError.new(path.to_s, "frontmatter missing or description empty")
        end
        body = instructions.strip
        return SkillError.new(path.to_s, "body is empty") if body.empty?

        Skill.new(name, description.strip, body, path.to_s, role, locked)
      rescue ex : YAML::ParseException | InvalidFrontmatter
        SkillError.new(path.to_s, "frontmatter is not valid YAML: #{ex.message}")
      rescue ex : ::Exception
        SkillError.new(path.to_s, "unreadable: #{ex.message}")
      end

      # frontmatter 必须是**合法** YAML 对象：旧实现把解析失败静默降级成
      # 「无 frontmatter」，于是坏 YAML 与「没写 frontmatter」无法区分，
      # 两者都只在 name 检查处兜到同一条含糊错误。现在坏 YAML 上抛，
      # 由 parse 转成可读 SkillError（契约 §4.2）。
      private def self.split_frontmatter(raw : String) : Tuple(String?, String?, String, String?, Bool)
        return {nil, nil, raw, nil, false} unless raw.starts_with?("---")
        closed = raw.index("---", 3)
        return {nil, nil, raw, nil, false} unless closed

        fm = raw[3...closed]
        body = raw[closed + 3..].lstrip("\r\n-")
        # 顶层不是 mapping（例如 frontmatter 只写了一行裸文本）与坏 YAML 同类：
        # 都是「frontmatter 无法解释」，同一条可读错误出去。
        meta = YAML.parse(fm).as_h? || raise InvalidFrontmatter.new("frontmatter is not a mapping")
        # 非字符串字段（数字 name、列表 description）当前静默当「缺失」处理：
        # as_s? 返回 nil，落到调用方的「name/description 缺失」可读错误。
        name = meta["name"]?.try(&.as_s?)
        description = meta["description"]?.try(&.as_s?)
        role = meta["role"]?.try(&.as_s?)
        # lock（M7.4-WP2 §9）：非 true 一律视为未锁——字符串 "true"/数字不当锁，
        # 免得 `lock: "no"` 这种手滑把技能永久锁死。
        locked = meta["lock"]?.try(&.as_bool?) || false
        {name, description, body, role, locked}
      end

      # allowlist 过滤（契约 §4.3）：nil = 通用全集，非空只保留指定名称。
      # 返回技能按名称排序（索引稳定，避免每次 turn 重排污染 prompt cache）。
      # 名字不能叫 `select`——那是 channel select 关键字，Crystal 里无法解析。
      def self.filter(skills : Array(Skill), allowlist : Array(String)? = nil) : Array(Skill)
        selected = allowlist.nil? ? skills : skills.select { |skill| allowlist.includes?(skill.name) }
        selected.sort_by(&.name)
      end

      # 注入 agent system prompt 的技能面（与工具面 describe 同款格式）。
      # role 指定（M4.4-WP2 角色卡）：仅注入通用技能（无 role）与匹配该
      # 角色的技能卡；role=nil 时不过滤角色。
      # allowlist（M7.4-WP1）：Agent 级技能白名单，先于角色过滤生效。
      def self.render(skills : Array(Skill), role : String? = nil,
                      allowlist : Array(String)? = nil) : String
        return "" if skills.empty?
        selected = filter(skills, allowlist)
        if role
          selected = selected.select { |entry| entry.role.nil? || entry.role == role }
        end
        return "" if selected.empty?
        String.build do |output|
          output << "## Skills\n"
          selected.each do |skill|
            output << "### #{skill.name}"
            output << ": #{skill.description}" unless skill.description.empty?
            output << "\n"
            output << skill.instructions
            output << "\n\n"
          end
        end.rstrip("\n")
      end
    end
  end
end
