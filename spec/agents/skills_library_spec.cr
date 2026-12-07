require "spec"
require "file_utils"
require "../../src/agents/skills/library"

# M7.4-WP1（#447）技能库模型：根目录、loaddir 校验、allowlist 与角色过滤。
# 契约 docs/design/proposals/skill-sedimentation.md §4。
def skills_lib_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skill-library-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

def write_lib_skill(dir : Path, name : String, frontmatter : String, body : String) : Path
  skill_dir = dir / name
  Dir.mkdir_p(skill_dir)
  path = skill_dir / "SKILL.md"
  File.write(path, "---\n#{frontmatter}\n---\n\n#{body}")
  path
end

module Sebas
  describe "技能库模型与生产路径（M7.4-WP1，#447）" do
    describe "根目录与名称校验（契约 §4.1）" do
      it "技能库根固定为 <home>/skills" do
        Agents::Skills.root("/srv/sebas-home").should eq(Path["/srv/sebas-home"] / "skills")
        Agents::Skills.root(Path["/srv/sebas-home"]).should eq(Path["/srv/sebas-home"] / "skills")
      end

      it "名称规则：小写字母数字开头，允许 . _ -，最长 64" do
        Agents::Skills.valid_name?("email-triage").should be_true
        Agents::Skills.valid_name?("a").should be_true
        Agents::Skills.valid_name?("v1.2_beta-x").should be_true

        Agents::Skills.valid_name?("").should be_false           # 空
        Agents::Skills.valid_name?("-lead").should be_false      # 非字母数字开头
        Agents::Skills.valid_name?("Upper").should be_false      # 大写
        Agents::Skills.valid_name?("with space").should be_false # 空格
        Agents::Skills.valid_name?("a/b").should be_false        # 路径分隔（穿越）
        Agents::Skills.valid_name?("..").should be_false         # 相对穿越
        Agents::Skills.valid_name?("a" * 65).should be_false     # 超长
        Agents::Skills.valid_name?("a" * 64).should be_true      # 边界内
      end

      it "名称过长与非法首字符都给出可读原因" do
        Agents::Skills.name_error("a" * 65).as(String).should contain("too long")
        Agents::Skills.name_error("-x").as(String).should contain("must be")
        Agents::Skills.name_error("ok").should be_nil
      end
    end

    describe "loader 校验（契约 §4.2）" do
      it "合法技能解析出 name/description/body/role" do
        dir = skills_lib_dir("ok")
        write_lib_skill(dir, "triage", "name: triage\ndescription: Sort the inbox\nrole: assistant",
          "1. Read\n2. Reply")
        skills, errors = Agents::Skills.load_dir(dir)
        errors.should be_empty
        skills.size.should eq(1)
        skill = skills.first
        skill.name.should eq("triage")
        skill.description.should eq("Sort the inbox")
        skill.role.should eq("assistant")
        skill.instructions.should contain("1. Read")
        FileUtils.rm_rf(dir)
      end

      it "坏 frontmatter（非 YAML / 非 mapping）转可读错误，不抛异常" do
        dir = skills_lib_dir("bad-yaml")
        write_lib_skill(dir, "broken", "name: [unclosed", "body")
        write_lib_skill(dir, "scalar", "just a plain string", "body")
        skills, errors = Agents::Skills.load_dir(dir)
        skills.should be_empty
        errors.size.should eq(2)
        errors.each(&.message.should(contain("frontmatter")))
        FileUtils.rm_rf(dir)
      end

      it "缺 name / 缺 description / 空正文都拒绝（不是 0 值放行）" do
        dir = skills_lib_dir("required")
        write_lib_skill(dir, "no-name", "description: d", "body")
        write_lib_skill(dir, "no-desc", "name: no-desc", "body")
        write_lib_skill(dir, "empty-body", "name: empty-body\ndescription: d", "   ")
        skills, errors = Agents::Skills.load_dir(dir)
        skills.should be_empty
        errors.size.should eq(3)
        FileUtils.rm_rf(dir)
      end

      it "非法名称（大写/路径穿越形态）与目录名不符都被拒绝" do
        dir = skills_lib_dir("name-rules")
        # 目录名合法但 frontmatter name 不符：两套事实源，拒绝
        write_lib_skill(dir, "folder-a", "name: other-name\ndescription: d", "body")
        # 目录名本身不合法（大写）
        write_lib_skill(dir, "BadDir", "name: BadDir\ndescription: d", "body")
        skills, errors = Agents::Skills.load_dir(dir)
        skills.should be_empty
        errors.size.should eq(2)
        messages = errors.map(&.message)
        messages.any?(&.includes?("does not match")).should be_true
        messages.any?(&.includes?("directory name invalid")).should be_true
        FileUtils.rm_rf(dir)
      end

      it "超限文件拒绝并给出字节数" do
        dir = skills_lib_dir("too-large")
        path = write_lib_skill(dir, "huge", "name: huge\ndescription: d", "x")
        # 直接写超限内容：loader 先查大小，不读全文
        File.write(path, "---\nname: huge\ndescription: d\n---\n" + ("x" * (Agents::Skills::MAX_SKILL_BYTES + 1)))
        skills, errors = Agents::Skills.load_dir(dir)
        skills.should be_empty
        errors.size.should eq(1)
        errors.first.message.should contain("file too large")
        FileUtils.rm_rf(dir)
      end

      it "坏一条不影响同目录其他技能（逐条隔离）" do
        dir = skills_lib_dir("mixed")
        write_lib_skill(dir, "good", "name: good\ndescription: fine", "body")
        write_lib_skill(dir, "bad", "name: [oops", "body")
        skills, errors = Agents::Skills.load_dir(dir)
        skills.map(&.name).should eq(["good"])
        errors.size.should eq(1)
        FileUtils.rm_rf(dir)
      end

      it "目录不存在 = 空库，不报错" do
        skills, errors = Agents::Skills.load_dir(Path[Dir.tempdir, "sebas-skill-library-spec", "absent"])
        skills.should be_empty
        errors.should be_empty
      end
    end

    describe "allowlist 与角色过滤（契约 §4.3）" do
      it "allowlist nil = 全集，非空 = 只指定名称，空数组 = 一个都不要" do
        generic = Agents::Skills::Skill.new("generic", "", "generic body", "/x")
        mail = Agents::Skills::Skill.new("mail", "", "mail body", "/x")

        Agents::Skills.filter([generic, mail], nil).map(&.name).should eq(["generic", "mail"])
        Agents::Skills.filter([generic, mail], ["mail"]).map(&.name).should eq(["mail"])
        Agents::Skills.filter([generic, mail], [] of String).should be_empty
      end

      it "render 同时受 allowlist 与 role 约束（加成，不是二选一）" do
        generic = Agents::Skills::Skill.new("generic", "g", "generic body", "/x")
        researcher = Agents::Skills::Skill.new("sprint", "s", "sprint body", "/x", "researcher")
        ops = Agents::Skills::Skill.new("ops-card", "o", "ops body", "/x", "ops")

        render = Agents::Skills.render([generic, researcher, ops], role: "researcher")
        render.should contain("generic body")
        render.should contain("sprint body")
        render.should_not contain("ops body")

        # allowlist 先裁剪：researcher 卡被 allowlist 排除后，role 过滤只剩 general
        Agents::Skills.render([generic, researcher, ops], role: "researcher", allowlist: ["generic"])
          .should_not contain("sprint body")

        # 空 allowlist 是明确的「一个都不要」，与 nil（全集）区分
        Agents::Skills.render([generic, researcher], allowlist: [] of String).should eq("")
      end

      it "渲染顺序按名称稳定（prompt cache 不因目录顺序抖动）" do
        zed = Agents::Skills::Skill.new("zed", "", "z", "/x")
        alpha = Agents::Skills::Skill.new("alpha", "", "a", "/x")
        first = Agents::Skills.render([zed, alpha])
        second = Agents::Skills.render([alpha, zed])
        first.should eq(second)
        first.index("alpha").as(Int32).should be < first.index("zed").as(Int32)
      end
    end

    describe "Library 组件（生产调用点共用）" do
      it "render 按库内技能渲染，坏文件只跳过不中断" do
        dir = skills_lib_dir("library")
        write_lib_skill(dir, "good", "name: good\ndescription: fine", "do the thing")
        write_lib_skill(dir, "bad", "name: [oops", "body")
        library = Agents::Skills::Library.new(dir)
        rendered = library.render
        rendered.should contain("### good: fine")
        rendered.should contain("do the thing")
        rendered.should_not contain("bad")
        FileUtils.rm_rf(dir)
      end

      it "allowlist 只放出指定技能；库为空时渲染为空串" do
        dir = skills_lib_dir("library-filter")
        write_lib_skill(dir, "keep", "name: keep\ndescription: d", "keep body")
        write_lib_skill(dir, "drop", "name: drop\ndescription: d", "drop body")
        library = Agents::Skills::Library.new(dir)
        rendered = library.render(["keep"])
        rendered.should contain("keep body")
        rendered.should_not contain("drop body")

        empty = Agents::Skills::Library.new(Path[Dir.tempdir, "sebas-skill-library-spec", "none-here"])
        empty.render.should eq("")
        FileUtils.rm_rf(dir)
      end

      # 角色卡隔离（契约 §4.3，Verifier must_fix-1）：主 turn（role=nil）只能拿到
      # 通用技能。带 role 的是分身专用角色卡，进主 turn 等于把分身提示词塞进
      # 主 agent 的上文。
      it "role=nil（主 turn）不注入任何带 role 的角色卡" do
        dir = skills_lib_dir("main-turn-isolation")
        write_lib_skill(dir, "generic", "name: generic\ndescription: d", "GENERIC")
        write_lib_skill(dir, "researcher-card",
          "name: researcher-card\ndescription: d\nrole: researcher", "RESEARCHER ONLY")
        library = Agents::Skills::Library.new(dir)

        main_turn = library.render
        main_turn.should contain("GENERIC")
        main_turn.should_not contain("RESEARCHER ONLY")

        as_researcher = library.render(role: "researcher")
        as_researcher.should contain("GENERIC")
        as_researcher.should contain("RESEARCHER ONLY")

        # 不匹配的角色拿不到别人的卡
        library.render(role: "ops").should_not contain("RESEARCHER ONLY")
        FileUtils.rm_rf(dir)
      end

      # 根不可解析（SEBAS_HOME 空白/主目录不可用，Verifier must_fix-3）：
      # 恒空库，绝不退回第二处目录。
      it "根不可用时是空库，不退回别的目录" do
        library = Agents::Skills::Library.unavailable
        library.root.should be_nil
        library.skills.should be_empty
        library.render.should eq("")
      end
    end
  end
end
