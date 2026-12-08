require "spec"
require "../../../src/agents/skills/skills"
require "../../../src/agents/skills/index"

module Sebas
  describe "技能索引（#446，契约 §6 渐进式披露）" do
    it "只含名称、描述与角色标记，不含正文" do
      skills = [
        ::Sebas::Agents::Skills::Skill.new("beta", "second procedure", "BODY-ONE", "/tmp/beta/SKILL.md"),
        ::Sebas::Agents::Skills::Skill.new("alpha", "first procedure", "BODY-TWO",
          "/tmp/alpha/SKILL.md", "ops"),
      ]
      text = ::Sebas::Agents::Skills::Index.render(skills)

      text.should contain("## Skills index (2)")
      text.should contain("- alpha: first procedure [role: ops]")
      text.should contain("- beta: second procedure")
      text.should_not contain("BODY-ONE")
      text.should_not contain("BODY-TWO")
      # 正文入口写在索引里，模型才知道怎么按需读
      text.should contain("skills.view")
    end

    it "按名称排序，重复渲染字节相同（prompt cache 稳定性）" do
      skills = [
        ::Sebas::Agents::Skills::Skill.new("zeta", "z", "Z", "/tmp/zeta/SKILL.md"),
        ::Sebas::Agents::Skills::Skill.new("alpha", "a", "A", "/tmp/alpha/SKILL.md"),
        ::Sebas::Agents::Skills::Skill.new("mid", "m", "M", "/tmp/mid/SKILL.md"),
      ]
      first = ::Sebas::Agents::Skills::Index.render(skills)
      second = ::Sebas::Agents::Skills::Index.render(skills.reverse)

      second.should eq(first)
      # 已排序：alpha → mid → zeta
      first.index("- alpha").as(Int32).should be < first.index("- mid").as(Int32)
      first.index("- mid").as(Int32).should be < first.index("- zeta").as(Int32)
    end

    it "锁定的技能带 locked 标记" do
      skills = [
        ::Sebas::Agents::Skills::Skill.new("rules", "team rules", "R",
          "/tmp/rules/SKILL.md", nil, true),
      ]
      text = ::Sebas::Agents::Skills::Index.render(skills)
      text.should contain("- rules: team rules [locked]")
    end

    it "空集合渲染为空串（不伪造空标题）" do
      ::Sebas::Agents::Skills::Index.render([] of ::Sebas::Agents::Skills::Skill).should eq("")
    end

    it "digest 随技能内容变化，与渲染结果一一对应" do
      one = [::Sebas::Agents::Skills::Skill.new("a", "desc one", "A", "/tmp/a/SKILL.md")]
      two = [::Sebas::Agents::Skills::Skill.new("a", "desc two", "A", "/tmp/a/SKILL.md")]

      first = ::Sebas::Agents::Skills::Index.digest(one)
      ::Sebas::Agents::Skills::Index.digest(two).should_not eq(first)
      ::Sebas::Agents::Skills::Index.digest(one).should eq(first)
    end
  end
end
