# frozen_string_literal: true

# spec-external-ok: SKILL.md 与实现一致性用例（M12.5-WP5 #1059；契约
# sebas-cli-agent-facing.md §6.2，WBS §6 E11）。文档是事实源的下层：文中出现的
# sebas 命令必须都是已注册命令，P2 未实现方向不得写成可用能力。
require "spec"
require "json"
require "../../../src/sebas"
require "../../../src/platform/cli/cli_p1_catalog"

private SKILL_PATH = Path[__DIR__, "../../../docs/skills/sebas-cli/SKILL.md"].normalize

private def skill_text : String
  File.read(SKILL_PATH)
end

private def skill_commands : Array(String)
  commands = [] of String
  in_code = false
  skill_text.each_line do |line|
    if line.starts_with?("```")
      in_code = !in_code
      next
    end
    next unless in_code
    stripped = line.strip
    next unless stripped.starts_with?("sebas ")
    # 第一个非 flag、非占位符的词才是命令（示例统一带 --json 等全局 flag）
    first = stripped.split.reject { |token| token.starts_with?("-") || token.starts_with?("<") }[1]?
    commands << first if first
  end
  commands.uniq
end

module Sebas
  module Platform
    module CLI
      describe "SKILL.md 与实现一致（M12.5-WP5 #1059，E11）" do
        it "SKILL.md 存在于约定路径，frontmatter 含 name 与带触发词 description" do
          File.exists?(SKILL_PATH).should be_true
          text = skill_text
          text.starts_with?("---").should be_true
          text.should contain("name: sebas-cli")
          description = text.lines.find(&.starts_with?("description:"))
          description = description.should_not be_nil
          description.size.should be > 20
        end

        it "文中命令全部为已注册命令（help/候选同源），无未实现占位" do
          commands = skill_commands
          commands.should_not be_nil
          commands.size.should be > 10
          commands.each do |command|
            CommandCatalog.known_command?(command).should be_true,
              "SKILL.md 提到未注册命令: sebas #{command}"
          end
        end

        it "P2 方向 logs/usage/secrets/cron/memory 不得写成命令" do
          text = skill_text
          %w[logs usage secrets cron memory].each do |forbidden|
            text.should_not contain("sebas #{forbidden}"),
              "SKILL.md 把 P2 方向写成命令: sebas #{forbidden}"
          end
        end

        it "必记约束齐备：退出码 0–6、环境变量、--input -、审批 --by、事件有界" do
          text = skill_text
          ("0".."6").each do |code|
            text.should contain("`#{code}`"), "退出码表缺 #{code}"
          end
          %w[SEBAS_HOME SEBAS_DISCOVERY SEBAS_TOKEN NO_COLOR].each do |env|
            text.should contain(env)
          end
          text.should contain("--input <path|->")
          text.should contain("--by <name>")
          text.should contain("--limit")
          text.should contain("--duration")
          text.should contain("doctor --json")
        end
      end
    end
  end
end
