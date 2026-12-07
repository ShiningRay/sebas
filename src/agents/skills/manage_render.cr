require "json"
require "./skills"

# SKILL.md 渲染与未知 frontmatter 保留（M7.4-WP2，#445）。
#
# 单独成文件的理由同 manage_paths.cr：这段逻辑承载「改正文不能顺带毁掉治理
# 元数据」这条数据安全约束，值得被单独复审；也是单文件体量纪律的一部分。
#
# 由 Manager include。
module Sebas
  module Agents
    module Skills
      module ManageRender
        # 已解析键之外的 frontmatter 键按原样保留（pin / usage_count / 自定义）。
        # 只保留能按行安全复原的**单行标量**；嵌套映射与块标量整键丢弃并 WARN——
        # 半残的 YAML 比没有更危险。
        KNOWN_FRONTMATTER_KEYS = %w[name description role lock]

        # 重写 SKILL.md。
        #
        # **未识别的 frontmatter 字段必须原样保留**：`pin` / `usage_count` /
        # 用户自定义键都由别的层（WP4 治理、人）维护，patch 正文却把它们抹掉
        # 是最难排查的一类数据丢失——用户只改了措辞，治理状态与自定义元数据
        # 静默归零。所以这里以现有 frontmatter 为底，只覆盖本次显式提到的键。
        private def render_skill(op : Op, current : Skill?) : String
          description = op.description || current.try(&.description) || ""
          body = op.body || current.try(&.instructions) || ""
          role = op.role || current.try(&.role)
          locked = current.try(&.locked) || false
          extras = current ? preserved_frontmatter(current.path) : {} of String => String
          String.build do |io|
            io << "---\n"
            io << "name: " << yaml_scalar(op.name) << "\n"
            io << "description: " << yaml_scalar(description) << "\n"
            io << "role: " << yaml_scalar(role) << "\n" if role
            io << "lock: true\n" if locked
            extras.each { |key, value| io << key << ": " << value << "\n" }
            io << "---\n\n"
            io << body.strip << "\n"
          end
        end

        # 已解析键之外的 frontmatter 行，按原样（已渲染好的 YAML 片段）保留。
        # 只保留标量形态的键；无法按行安全复原的（多行块、嵌套映射）整键丢弃
        # 并 WARN——半残的 YAML 比没有更危险。

        private def preserved_frontmatter(skill_path : String) : Hash(String, String)
          raw = File.read(skill_path)
          return {} of String => String unless raw.starts_with?("---")
          closed = raw.index("---", 3)
          return {} of String => String unless closed
          extras = {} of String => String
          raw[3...closed].each_line do |line|
            stripped = line.rstrip
            next if stripped.strip.empty? || stripped.strip.starts_with?("#")
            # 只处理顶层 `key: value` 单行标量；缩进行（嵌套/块）跳过本键
            next if stripped.starts_with?(" ") || stripped.starts_with?("\t")
            key = stripped.split(":", 2).first?.try(&.strip)
            next unless key
            next if KNOWN_FRONTMATTER_KEYS.includes?(key)
            value = stripped.split(":", 2)[1]?.try(&.strip) || ""
            if value.empty?
              # 无值 = 嵌套映射/块标量。按行复原会拼出半残 YAML，整键丢弃——
              # 但**必须 WARN**：用户看到「patch 成功」却丢了治理元数据，
              # 不吭声就是静默数据丢失。
              Log.warn { "skills patch: dropping non-scalar frontmatter key '#{key}' (#{skill_path})" }
              next
            end
            extras[key] = value
          end
          extras
        rescue ex : ::Exception
          Log.warn(exception: ex) { "skills patch: cannot preserve unknown frontmatter (#{skill_path})" }
          {} of String => String
        end

        # 最小 YAML 标量转义：正文里的引号/冒号不该破坏 frontmatter。
        private def yaml_scalar(value : String) : String
          JSON::Any.new(value).to_json # JSON 字符串是合法 YAML 双引号标量
        end
      end
    end
  end
end
