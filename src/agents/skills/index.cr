require "digest/sha256"
require "./skills"

# 技能索引（M7.4-WP3，#446；契约 skill-sedimentation.md §7/§10）。
#
# system prompt 只注入**紧凑索引**（名称 + 描述 + 触发条件），正文与 references
# 由 `skills.view` 按需加载——即渐进式披露。理由不是省 token 的局部优化：技能
# 数量增长时全量正文会把每个 turn 的 prompt 撑爆，且「读了但不该用」的正文
# 会诱导模型套用不相关流程。
#
# 索引必须**字节稳定**：同一组技能在任意 turn 渲染结果完全相同（按名称排序、
# 无时间戳、无 usage 计数、无会话相关信息）。任何随会话变化的字段都会让
# prompt 前缀失效，把 provider 的 prompt cache 打成全 miss——技能数量越多，
# 这笔隐性成本越大。
module Sebas
  module Agents
    module Skills
      module Index
        HEADER = "## Skills index"
        FOOTER = "正文与 references 不在上文；需要时调用 `skills.view`（参数 name，可选 references 文件路径）再读取。"

        # 渲染索引；`skills` 由调用方先按 allowlist / 角色视距过滤。
        def self.render(skills : Array(Skill)) : String
          selected = Skills.filter(skills)
          return "" if selected.empty?

          String.build do |output|
            output << HEADER << " (" << selected.size << ")\n"
            selected.each { |skill| output << line(skill) }
            output << "\n" << FOOTER << "\n"
          end.rstrip("\n")
        end

        # 索引指纹：用于「技能是否变了」的判定与变更通知去重。
        def self.digest(skills : Array(Skill)) : String
          ::Digest::SHA256.hexdigest(render(skills))
        end

        private def self.line(skill : Skill) : String
          String.build do |output|
            output << "- " << skill.name
            output << ": " << skill.description unless skill.description.empty?
            output << " [role: " << skill.role << "]" unless skill.role.nil?
            output << " [locked]" if skill.locked
            output << "\n"
          end
        end
      end
    end
  end
end
