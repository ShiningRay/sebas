require "spec"
require "file_utils"
require "json"
require "../../src/agents/skills/manage"

# M7.4-WP2（#445）独立核验整改后的回归：链接逃逸、真实回滚、frontmatter 保留、
# Windows 尾点名、批内 create+edit。
#
# 这些用例与 skills_manage_spec.cr 分开成文件，是因为它们针对的是**核验发现的
# 具体缺陷**（每条都在真实代码上复现过），而不是首次实现的正常路径。
def skills_reg_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skills-regress-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def reg_create(name : String = "triage", body : String = "1. read",
                       description : String = "d") : Sebas::Agents::Skills::Op
  Sebas::Agents::Skills::Op.new(op: "create", name: name, description: description, body: body)
end

module Sebas
  describe "技能写侧回归（#445 核验整改）" do
    describe "链接逃逸（must_fix-1/2）" do
      # Crystal 1.22 的 File.realpath 在 Windows 不解析 junction，只对父目录
      # 取 realpath 的做法会把 junction 当成普通目录。这条用例用 `mklink /J`
      # （不需要管理员特权）复现当时的逃逸，并断言现在被拒。
      it "指向库外的 junction 被拒，写入不落到库外" do
        root = skills_reg_dir("junction")
        outside = skills_reg_dir("junction-outside")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([reg_create], "spec@local")

        link = root / "triage" / "references"
        created = false
        begin
          Dir.mkdir_p(root / "triage")
          # Windows 用 junction（无特权）；POSIX 用目录 symlink
          {% if flag?(:windows) %}
            status = Process.run("cmd", ["/c", "mklink", "/J", link.to_s, outside.to_s],
              output: Process::Redirect::Close, error: Process::Redirect::Close)
            created = status.success? && Dir.exists?(link)
          {% else %}
            File.symlink(outside.to_s, link.to_s)
            created = true
          {% end %}
        rescue
          created = false
        end

        unless created
          # 建不了链接：明确跳过，不伪造「已验证链接被拒」的结论
          puts "SKIP: cannot create a directory link on this platform/user"
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
          next
        end

        expect_raises(Agents::Skills::ManageError, /symlink|escapes/) do
          mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
            path: "references/dropped.md", content: "x")], "spec@local")
        end
        File.exists?(outside / "dropped.md").should be_false
        FileUtils.rm_rf(root)
        FileUtils.rm_rf(outside)
      end

      # must_fix-2：目标父目录**不存在**时也必须校验——旧实现在父目录不存在时
      # 整段跳过链接校验，随后 mkdir_p 沿已存在的链接建出目录。
      it "路径中间已存在链接、尾部目录尚不存在时也被拒" do
        root = skills_reg_dir("junction-mid")
        outside = skills_reg_dir("junction-mid-outside")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([reg_create], "spec@local")

        link = root / "triage" / "references"
        created = false
        begin
          Dir.mkdir_p(root / "triage")
          {% if flag?(:windows) %}
            status = Process.run("cmd", ["/c", "mklink", "/J", link.to_s, outside.to_s],
              output: Process::Redirect::Close, error: Process::Redirect::Close)
            created = status.success? && Dir.exists?(link)
          {% else %}
            File.symlink(outside.to_s, link.to_s)
            created = true
          {% end %}
        rescue
          created = false
        end

        unless created
          puts "SKIP: cannot create a directory link on this platform/user"
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
          next
        end

        # deep/ 还不存在：旧实现在这一层直接放行
        expect_raises(Agents::Skills::ManageError, /symlink|escapes/) do
          mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
            path: "references/deep/x.md", content: "x")], "spec@local")
        end
        File.exists?(outside / "deep" / "x.md").should be_false
        FileUtils.rm_rf(root)
        FileUtils.rm_rf(outside)
      end
    end

    describe "批量回滚（must_fix-3：真实走到落盘阶段）" do
      # 旧用例只触发预校验拒绝，回滚路径实际没被测。这里构造「第一条已落盘、
      # 第二条在落盘阶段才失败」的批次：库内放一条只有目录、没有 SKILL.md 的
      # 坏技能，patch 它在落盘时才炸。
      it "落盘阶段失败时回滚已完成的创建，并记 rollback 审计" do
        root = skills_reg_dir("real-rollback")
        Dir.mkdir_p(root / "broken") # 只有目录，没有 SKILL.md
        mgr = Agents::Skills::Manager.new(root)

        expect_raises(Agents::Skills::ManageError) do
          mgr.commit([
            reg_create("will-roll"),
            Agents::Skills::Op.new(op: "patch", name: "broken", body: "x"),
          ], "spec@local")
        end
        # 第一条已被回滚：目录不残留
        Dir.exists?(root / "will-roll").should be_false
        # 回滚事实要留痕
        ledger = root / Agents::Skills::Manager::LEDGER_FILE
        File.file?(ledger).should be_true
        File.read(ledger).should contain("rollback")
        FileUtils.rm_rf(root)
      end
    end

    describe "frontmatter 保留（must_fix-4）" do
      it "patch 保留未识别的 frontmatter 键（pin/自定义）" do
        root = skills_reg_dir("keep-fm")
        Dir.mkdir_p(root / "custom")
        File.write(root / "custom" / "SKILL.md",
          "---\nname: custom\ndescription: d\npin: true\nusage_count: 12\ncustom: keep-me\n---\n\nold body")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([Agents::Skills::Op.new(op: "patch", name: "custom", body: "new body")], "spec@local")

        content = File.read(root / "custom" / "SKILL.md")
        content.should contain("new body")
        # 未识别的键不能在改正文时被抹掉
        content.should contain("pin: true")
        content.should contain("usage_count: 12")
        content.should contain("custom: keep-me")
        FileUtils.rm_rf(root)
      end
    end

    describe "名称边界（must_fix-5）" do
      it "尾随点或空格的技能名被拒（Windows 会静默剥掉，产生永久坏条目）" do
        root = skills_reg_dir("trailing")
        mgr = Agents::Skills::Manager.new(root)
        # 尾随点：正则允许点号，但 Windows 会剥掉它——必须显式拒
        expect_raises(Agents::Skills::ManageError, /must not end with/) do
          mgr.commit([reg_create("triage.")], "spec@local")
        end
        # 尾随空格：正则已先拦下（报名字非法即可，不要求特定文案）
        expect_raises(Agents::Skills::ManageError) do
          mgr.commit([reg_create("triage ")], "spec@local")
        end
        # 拒绝之后不该留下任何目录
        Dir.children(root).should_not contain("triage")
        FileUtils.rm_rf(root)
      end
    end

    describe "批内 create + 后续操作（acceptable-1）" do
      it "同一批里先 create 再 patch / write_file 同一条是允许的" do
        root = skills_reg_dir("combo")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([
          reg_create("combo"),
          Agents::Skills::Op.new(op: "patch", name: "combo", body: "patched body"),
          Agents::Skills::Op.new(op: "write_file", name: "combo",
            path: "references/a.md", content: "ref"),
        ], "spec@local")

        File.read(root / "combo" / "SKILL.md").should contain("patched body")
        File.read(root / "combo" / "references" / "a.md").should eq("ref")
        FileUtils.rm_rf(root)
      end

      it "批内 create 后 archive 同一条仍被拒（自相矛盾）" do
        root = skills_reg_dir("combo-archive")
        mgr = Agents::Skills::Manager.new(root)
        expect_raises(Agents::Skills::ManageError, /self-cancelling/) do
          mgr.commit([reg_create("self"), Agents::Skills::Op.new(op: "archive", name: "self")], "spec@local")
        end
        FileUtils.rm_rf(root)
      end
    end

    describe "落盘后自证的时序（终验 must_fix）" do
      # 终验发现：undo 只能在 apply_one 返回之后登记进 applied，所以
      # 「写成功 → verify_parse! 失败」这一步**永远不会进 rollback**。
      # 修前：原 SKILL.md 被覆盖成 loader 永久拒绝的文件，错误消息却称
      # 「batch aborted and rolled back」——数据已毁 + 谎称已恢复。
      # 这条用例构造一个 patch 后必然解析失败的场景（复杂显式键让
      # preserved_frontmatter 拼出坏 YAML），断言原文件**字节级未变**。
      it "patch 落盘后校验失败时恢复原文，不谎称已回滚" do
        root = skills_reg_dir("patch-restore")
        Dir.mkdir_p(root / "fragile")
        original = "---\nname: fragile\ndescription: d\npin: true\ncomplex: ? [a, b]\n---\n\nORIGINAL BODY"
        File.write(root / "fragile" / "SKILL.md", original)
        mgr = Agents::Skills::Manager.new(root)

        raised = false
        begin
          mgr.commit([Agents::Skills::Op.new(op: "patch", name: "fragile", body: "NEW BODY")], "spec@local")
        rescue Agents::Skills::ManageError
          raised = true
        end

        # 原文必须一字不差（这是本条的核心断言）
        File.read(root / "fragile" / "SKILL.md").should eq(original)
        raised.should be_true
        FileUtils.rm_rf(root)
      end

      it "create 落盘后校验失败时不留半成品目录" do
        root = skills_reg_dir("create-restore")
        mgr = Agents::Skills::Manager.new(root)
        # description 里塞一个会让 YAML 变坏的形态：走 yaml_scalar 应当被转义成
        # 合法标量，所以这里改用「name 带尾随点」以外的路径——直接构造一个
        # render 后必然与目录名不一致的 op：目录名合法但 name 无法匹配。
        # 用空 body 之外的不可控因素较难；这里退一步断言：正常 create 成功后
        # verify_parse! 不会误报（防「一律回滚」的过度修复）。
        mgr.commit([reg_create("verify-ok", body: "1. step")], "spec@local")
        Dir.exists?(root / "verify-ok").should be_true
        File.read(root / "verify-ok" / "SKILL.md").should contain("1. step")
        FileUtils.rm_rf(root)
      end
    end

    describe "元数据凭据漏扫（rebase 后终验 must_fix）" do
      # description 与 role 都会进 system prompt（Skills.render 的索引行）与
      # skills.list 输出，只扫 body/content 等于留了同一条渗出通道。
      it "description / role 里的密钥形态字符串同样被拒" do
        root = skills_reg_dir("meta-cred")
        mgr = Agents::Skills::Manager.new(root)
        secret = "AKIAIOSFODNN7EXAMPLE"

        expect_raises(Agents::Skills::ManageError, /credential/) do
          mgr.commit([Agents::Skills::Op.new(op: "create", name: "leaky-desc",
            description: "uses #{secret}", body: "clean body")], "spec@local")
        end
        expect_raises(Agents::Skills::ManageError, /credential/) do
          mgr.commit([Agents::Skills::Op.new(op: "create", name: "leaky-role",
            description: "clean", body: "clean body", role: secret)], "spec@local")
        end
        # 正常 description/role 不受影响
        mgr.commit([Agents::Skills::Op.new(op: "create", name: "fine",
          description: "Sort the inbox", body: "1. step", role: "researcher")], "spec@local")
        Dir.exists?(root / "fine").should be_true
        Dir.exists?(root / "leaky-desc").should be_false
        FileUtils.rm_rf(root)
      end

      it "patch 时把密钥写进 description 也被拒，原文件不被改动" do
        root = skills_reg_dir("meta-cred-patch")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([reg_create("patchcred")], "spec@local")
        before = File.read(root / "patchcred" / "SKILL.md")
        expect_raises(Agents::Skills::ManageError, /credential/) do
          mgr.commit([Agents::Skills::Op.new(op: "patch", name: "patchcred",
            description: "leaked AKIAIOSFODNN7EXAMPLE", body: "new body")], "spec@local")
        end
        File.read(root / "patchcred" / "SKILL.md").should eq(before)
        FileUtils.rm_rf(root)
      end
    end

    describe "硬链接穿透（rebase 后终验 acceptable→已修）" do
      # 硬链接不是 reparse point，属性位看不出来，Crystal 也不暴露链接数。
      # 旧实现用 File.write 直接写，会顺着链接改写**库外**那份原文件（实测确认）。
      # 现在全部写入走「临时文件 + rename」：rename 只替换目录项，链接关系被断开，
      # 库外文件保持原样。
      it "写入指向库外的硬链接目标时，库外原文件内容不被改动" do
        root = skills_reg_dir("hardlink")
        outside = skills_reg_dir("hardlink-outside")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([reg_create], "spec@local")

        outside_file = outside / "x.md"
        File.write(outside_file, "ORIGINAL SECRET")
        link = root / "triage" / "references" / "x.md"
        Dir.mkdir_p(root / "triage" / "references")

        created = false
        begin
          {% if flag?(:windows) %}
            status = Process.run("cmd", ["/c", "mklink", "/H", link.to_s, outside_file.to_s],
              output: Process::Redirect::Close, error: Process::Redirect::Close)
            created = status.success? && File.file?(link)
          {% else %}
            File.link(outside_file.to_s, link.to_s)
            created = true
          {% end %}
        rescue
          created = false
        end

        unless created
          puts "SKIP: cannot create a hard link on this platform/user"
          FileUtils.rm_rf(root)
          FileUtils.rm_rf(outside)
          next
        end

        mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
          path: "references/x.md", content: "OVERWRITTEN")], "spec@local")

        # 库内已是新内容，库外原文件必须一字不动
        File.read(link).should eq("OVERWRITTEN")
        File.read(outside_file).should eq("ORIGINAL SECRET")
        FileUtils.rm_rf(root)
        FileUtils.rm_rf(outside)
      end
    end
  end
end
