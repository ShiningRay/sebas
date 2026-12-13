require "json"
require "yaml"
require "./result"
require "../../agents/skills/manage"
require "../../agents/skills/curator"
require "../../agents/skills/usage"
require "../../agents/skills/skills"

# 技能库只读视图（M9.3-WP3 #716，契约 capability-admin-view.md §3.3–§3.4）。
#
# 两条命令都不写 usage、不过审批门、不受 `tools.allow` 裁剪——管理面看的是
# 「库里有什么」，与 agent 侧 `skills.list` / `skills.view` 是不同边界。
#
# `stale` 不在这里重写判定：直接调 `Curator#stale_candidates`，与自动归档同一段
# 代码。两条口径（无 usage 不算候选、locked/pinned 跳过）只允许一处实现。
module Sebas
  module Admin
    module Service
      class SkillsView
        def initialize(root : String | Path)
          @root = Path[root]
        end

        # 列表：`Manager#index` 的五个字段叠加 usage 与 stale。
        def list(params : Hash(String, JSON::Any)) : Result
          entries = ::Sebas::Agents::Skills::Manager.new(@root).index
          usage, usage_available = ::Sebas::Agents::Skills::UsageStore.new(@root).all_with_status
          stale = ::Sebas::Agents::Skills::Curator.new(@root).stale_candidates.to_set

          skills = entries.map do |entry|
            stats = usage[entry.name]?
            {
              "name"        => JSON::Any.new(entry.name),
              "description" => JSON::Any.new(entry.description),
              "role"        => JSON::Any.new(entry.role),
              "path"        => JSON::Any.new(entry.path),
              "locked"      => JSON::Any.new(entry.locked),
              "usage"       => JSON::Any.new(usage_object(stats)),
              "stale"       => JSON::Any.new(stale.includes?(entry.name)),
            } of String => JSON::Any
          end

          Result.ok({
            "skills"          => JSON::Any.new(skills.map { |item| JSON::Any.new(item) }),
            "usage_available" => JSON::Any.new(usage_available),
          })
        end

        # 单技能正文：直读 `Manager#view` 的解析结果，不记录 view 计数。
        def view(params : Hash(String, JSON::Any)) : Result
          name = params["name"]?.try(&.as_s?)
          return Result.invalid("name is required") if name.nil?
          return Result.invalid("name must be a non-empty string") if name.strip.empty?

          dir = @root / name
          return Result.failure("not_found: skill #{name}", 404) unless Dir.exists?(dir)
          skill_file = dir / "SKILL.md"
          return Result.failure("not_found: skill #{name} has no SKILL.md", 404) unless File.file?(skill_file)

          parsed = ::Sebas::Agents::Skills.parse(skill_file, expected_name: name)
          if parsed.is_a?(::Sebas::Agents::Skills::SkillError)
            return Result.failure("not_found: skill #{name} is invalid: #{parsed.message}", 404)
          end

          Result.ok({
            "name"         => JSON::Any.new(parsed.name),
            "body"         => JSON::Any.new(parsed.instructions),
            "front_matter" => front_matter(File.read(skill_file)),
            "role"         => JSON::Any.new(parsed.role),
            "path"         => JSON::Any.new(parsed.path),
            "locked"       => JSON::Any.new(parsed.locked),
          })
        end

        # `usage.count` 是三类动作之和（契约 §3.3 只暴露 count 与最近活动）；
        # 无记录时给 0/null，但 `usage_available=false` 会同时告诉调用方这是
        # 「读失败」而不是「确实没用过」。
        private def usage_object(stats : ::Sebas::Agents::Skills::Usage?) : Hash(String, JSON::Any)
          if stats.nil?
            return {
              "count"         => JSON::Any.new(0_i64),
              "last_activity" => JSON::Any.new(nil),
            }
          end
          {
            "count"         => JSON::Any.new(stats.use_count + stats.view_count + stats.patch_count),
            "last_activity" => JSON::Any.new(stats.last_activity_at),
          }
        end

        # frontmatter 原样回读为对象（契约 §3.4 的 `front_matter`）：只读展示
        # 需要看到技能自述的字段，管理面不解释、不重写。
        private def front_matter(raw : String) : JSON::Any
          empty = JSON::Any.new({} of String => JSON::Any)
          text = raw.gsub("\r\n", "\n").strip
          return empty unless text.starts_with?("---")
          rest = text[3..]
          close = rest.index("\n---")
          return empty if close.nil?
          yaml = rest[0, close]
          JSON.parse(YAML.parse(yaml).to_json)
        rescue
          JSON::Any.new({} of String => JSON::Any)
        end
      end
    end
  end
end
