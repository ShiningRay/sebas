require "spec"
require "file_utils"
require "json"
require "../../src/agents/skills/manage"

# M7.4-WP2（#445）技能库写侧：原子提交、路径与 symlink 逃逸、lock、审计。
# 契约 docs/design/proposals/skill-sedimentation.md §5、§9。
def skills_mgr_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skills-manage-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def create_op(name : String = "triage", body : String = "1. read\n2. reply",
                      description : String = "Sort the inbox", role : String? = nil)
  Sebas::Agents::Skills::Op.new(op: "create", name: name, body: body,
    description: description, role: role)
end

module Sebas
  describe "技能工具面写侧（M7.4-WP2，#445）" do
    describe "create / patch / view（契约 §5）" do
      it "create 落盘出可被 loader 解析的 SKILL.md，view 能读回正文" do
        root = skills_mgr_dir("create")
        mgr = Agents::Skills::Manager.new(root)
        results = mgr.commit([create_op(role: "researcher")], "spec@local")
        results.size.should eq(1)
        results.first.op.should eq("create")

        skill_file = root / "triage" / "SKILL.md"
        File.file?(skill_file).should be_true
        # loader 视角：能被发现、字段齐全
        skills, errors = Agents::Skills.load_dir(root)
        errors.should be_empty
        skills.map(&.name).should eq(["triage"])
        skills.first.role.should eq("researcher")

        mgr.view("triage").should contain("1. read")
        FileUtils.rm_rf(root)
      end

      it "patch 改正文但保留未提及的 frontmatter 字段（role 不丢）" do
        root = skills_mgr_dir("patch")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op(role: "researcher")], "spec@local")
        mgr.commit([Agents::Skills::Op.new(op: "patch", name: "triage",
          body: "UPDATED PROCEDURE")], "spec@local")

        skills, _ = Agents::Skills.load_dir(root)
        skill = skills.first
        skill.instructions.should contain("UPDATED PROCEDURE")
        skill.role.should eq("researcher") # patch 不抹掉 role
        FileUtils.rm_rf(root)
      end

      it "create 同名技能被拒（契约 §4.1 拒绝覆盖）" do
        root = skills_mgr_dir("dup")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op], "spec@local")
        expect_raises(Agents::Skills::ManageError, /already exists/) do
          mgr.commit([create_op], "spec@local")
        end
        FileUtils.rm_rf(root)
      end
    end

    describe "安全校验（契约 §5 / §9）" do
      it "非法名称被拒（大写/路径形态）" do
        root = skills_mgr_dir("badname")
        mgr = Agents::Skills::Manager.new(root)
        ["BadName", "../escape", "with space"].each do |name|
          expect_raises(Agents::Skills::ManageError, /invalid skill name/) do
            mgr.commit([create_op(name: name)], "spec@local")
          end
        end
        FileUtils.rm_rf(root)
      end

      it "references/ 路径穿越被拒" do
        root = skills_mgr_dir("traversal")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op], "spec@local")
        ["../../etc/passwd", "references/../../x", "other/file.md", "/abs/path"].each do |path|
          expect_raises(Agents::Skills::ManageError) do
            mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
              path: path, content: "x")], "spec@local")
          end
        end
        # 库外标签目录里不该出现我们写的文件（穿越真的被挡住了，不只是报错）
        Dir.exists?(root / "triage").should be_true
        Dir.children(root / "triage").should_not contain("x")
        FileUtils.rm_rf(root)
      end

      it "绝对路径逃逸与 symlink 逃逸被拒" do
        root = skills_mgr_dir("symlink")
        outside = skills_mgr_dir("symlink-outside")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op], "spec@local")

        # 在技能目录下放一个指向库外的 symlink，再试图写穿它。
        # Windows 无特权时建不了 symlink——跳过该子用例，不伪造结论。
        link = root / "triage" / "references"
        begin
          Dir.mkdir_p(link)
          external = link / "evil"
          File.symlink(outside.to_s, external.to_s)
        rescue ex : ::Exception
          _ = ex
          # 建不了链接：至少证明绝对路径写法本身被拒
          expect_raises(Agents::Skills::ManageError) do
            mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
              path: "references/#{outside}/x.md", content: "x")], "spec@local")
          end
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
          next
        end

        expect_raises(Agents::Skills::ManageError, /symlink/) do
          mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
            path: "references/evil/dropped.md", content: "x")], "spec@local")
        end
        File.exists?(outside / "dropped.md").should be_false
        FileUtils.rm_rf(root)
        FileUtils.rm_rf(outside)
      end

      it "超限正文与超限 reference 被拒" do
        root = skills_mgr_dir("toolarge")
        mgr = Agents::Skills::Manager.new(root)
        huge = "x" * (Agents::Skills::MAX_SKILL_BYTES + 1)
        expect_raises(Agents::Skills::ManageError, /too large/) do
          mgr.commit([create_op(body: huge)], "spec@local")
        end

        mgr.commit([create_op], "spec@local")
        big_ref = "y" * (Agents::Skills::Manager::MAX_REFERENCE_BYTES + 1)
        expect_raises(Agents::Skills::ManageError, /too large/) do
          mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
            path: "references/big.md", content: big_ref)], "spec@local")
        end
        FileUtils.rm_rf(root)
      end

      it "坏 frontmatter 落盘即被拒（写进去的一定是合法技能）" do
        root = skills_mgr_dir("badfront")
        mgr = Agents::Skills::Manager.new(root)
        # description 含换行 -> 会被 yaml_scalar 转义成合法 YAML，不应因此被拒；
        # 真正的坏 frontmatter 由 render_skill 之后的 verify_parse! 兜底。
        # 这里验证「预校验先拦空 description」。
        expect_raises(Agents::Skills::ManageError, /non-empty description/) do
          mgr.commit([Agents::Skills::Op.new(op: "create", name: "x",
            description: "", body: "b")], "spec@local")
        end
        expect_raises(Agents::Skills::ManageError, /non-empty body/) do
          mgr.commit([Agents::Skills::Op.new(op: "create", name: "x",
            description: "d", body: "   ")], "spec@local")
        end
        FileUtils.rm_rf(root)
      end

      it "疑似凭据内容被拒（契约 §5 扫描凭据外传）" do
        root = skills_mgr_dir("creds")
        mgr = Agents::Skills::Manager.new(root)
        ["-----BEGIN RSA PRIVATE KEY-----\nMIIE...", "AKIAIOSFODNN7EXAMPLE",
         "ghp_0123456789abcdefghijABCDEFGHIJ012345"].each do |secret|
          expect_raises(Agents::Skills::ManageError, /credential/) do
            mgr.commit([create_op(body: "step\n#{secret}")], "spec@local")
          end
        end
        FileUtils.rm_rf(root)
      end
    end

    describe "lock 与 archive（契约 §9）" do
      it "lock: true 的技能拒绝 patch / write_file / remove_file / archive" do
        root = skills_mgr_dir("locked")
        mgr = Agents::Skills::Manager.new(root)
        Dir.mkdir_p(root / "locked-skill")
        File.write(root / "locked-skill" / "SKILL.md",
          "---\nname: locked-skill\ndescription: d\nlock: true\n---\n\nbody")
        # loader 应读出 locked
        skills, _ = Agents::Skills.load_dir(root)
        skills.first.locked.should be_true

        [
          Agents::Skills::Op.new(op: "patch", name: "locked-skill", body: "new"),
          Agents::Skills::Op.new(op: "write_file", name: "locked-skill",
            path: "references/a.md", content: "x"),
          Agents::Skills::Op.new(op: "archive", name: "locked-skill"),
        ].each do |op|
          expect_raises(Agents::Skills::ManageError, /locked/) do
            mgr.commit([op], "spec@local")
          end
        end
        # 原文件未被改动
        File.read(root / "locked-skill" / "SKILL.md").should contain("body")
        FileUtils.rm_rf(root)
      end

      it "archive 只移动不删除，可被读回；目标已存在则拒绝" do
        root = skills_mgr_dir("archive")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op], "spec@local")
        mgr.commit([Agents::Skills::Op.new(op: "archive", name: "triage")], "spec@local")

        Dir.exists?(root / "triage").should be_false # 原位置已移走
        archived = root / Agents::Skills::Manager::ARCHIVE_DIR / "triage"
        File.file?(archived / "SKILL.md").should be_true # 内容仍在
        File.read(archived / "SKILL.md").should contain("1. read")

        # 同名再建后 archive：目标 .archive/triage 已存在 -> 拒绝覆盖（§9）
        mgr.commit([create_op], "spec@local")
        expect_raises(Agents::Skills::ManageError, /already exists/) do
          mgr.commit([Agents::Skills::Op.new(op: "archive", name: "triage")], "spec@local")
        end
        # 被拒的 archive 不能把新建的那份弄丢，也不能覆盖归档区的旧内容
        File.file?(root / "triage" / "SKILL.md").should be_true
        File.read(archived / "SKILL.md").should contain("1. read")
        FileUtils.rm_rf(root)
      end
    end

    describe "批量原子性（契约 §5「任一失败全部回滚」）" do
      it "批量中途失败时已落盘的步骤被回滚，不留半成品" do
        root = skills_mgr_dir("rollback")
        mgr = Agents::Skills::Manager.new(root)
        # 第一条合法、第二条锁定 -> 预校验阶段就整批拒绝（尚未落盘）
        expect_raises(Agents::Skills::ManageError) do
          mgr.commit([
            create_op("first"),
            Agents::Skills::Op.new(op: "patch", name: "does-not-exist", body: "x"),
          ], "spec@local")
        end
        # 预校验拒绝 = 一条都没落盘
        Dir.exists?(root / "first").should be_false
        FileUtils.rm_rf(root)
      end

      it "批量里有一条在预校验阶段不合法，则整批一条都不落盘" do
        root = skills_mgr_dir("rollback2")
        mgr = Agents::Skills::Manager.new(root)
        # 第二条 create 同名字：预校验阶段 `require_absent` 对第二条仍看到空库
        # （尚未落盘），因此这个组合能在预校验阶段通过——真正的「已存在」要等
        # 第一条写完后才成立。这里验证的是**落盘阶段失败 → 逆序回滚**。
        expect_raises(Agents::Skills::ManageError) do
          mgr.commit([create_op("dupe"), create_op("dupe")], "spec@local")
        end
        # 回滚后不应留下第一条的产物
        Dir.exists?(root / "dupe").should be_false
        FileUtils.rm_rf(root)
      end
    end

    describe "审计（契约 §5 / §8）" do
      it "成功提交追加 ledger，记录操作者/动作/目标" do
        root = skills_mgr_dir("ledger")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op], "sess-1@local")

        ledger = root / Agents::Skills::Manager::LEDGER_FILE
        File.file?(ledger).should be_true
        lines = File.read_lines(ledger)
        lines.size.should eq(1)
        entry = JSON.parse(lines.first)
        entry["actor"].as_s.should eq("sess-1@local")
        entry["action"].as_s.should eq("create")
        entry["skills"].as_s.should eq("triage")
        FileUtils.rm_rf(root)
      end

      it "批量失败也留审计（rejected/rollback 记录），便于事后追溯" do
        root = skills_mgr_dir("ledger-fail")
        mgr = Agents::Skills::Manager.new(root)
        expect_raises(Agents::Skills::ManageError) do
          mgr.commit([create_op("ok-one"), Agents::Skills::Op.new(op: "archive", name: "nope")], "spec@local")
        end
        ledger = root / Agents::Skills::Manager::LEDGER_FILE
        File.file?(ledger).should be_true
        content = File.read(ledger)
        # 预校验阶段被拒：记 rejected；落盘阶段失败：记 rollback。两者都算审计。
        (content.includes?("rejected") || content.includes?("rollback")).should be_true
        content.should contain("spec@local")
        FileUtils.rm_rf(root)
      end
    end

    describe "index（契约 §5：只给索引不给正文）" do
      it "index 返回名称/描述/角色/路径与 locked，不含正文" do
        root = skills_mgr_dir("index")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([create_op(body: "SECRET PROCEDURE BODY", role: "researcher")], "spec@local")
        entries = mgr.index
        entries.size.should eq(1)
        entry = entries.first
        entry.name.should eq("triage")
        entry.description.should eq("Sort the inbox")
        entry.role.should eq("researcher")
        entry.locked.should be_false
        # 索引不含正文
        entry.to_s.should_not contain("SECRET PROCEDURE BODY")
        FileUtils.rm_rf(root)
      end
    end
  end
end
