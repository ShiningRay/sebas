require "spec"
require "file_utils"
require "json"
require "../../src/tools/executor"

# M7.4-WP2（#445）技能工具面：三个工具的契约、审批声明与失败路径。
# 契约 docs/design/proposals/skill-sedimentation.md §5、§9。
def skills_tool_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skills-tools-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def tool_ctx(session : String = "agent:main:local:tui:spec") : Sebas::Tools::ToolContext
  db = Path[Dir.tempdir, "sebas-skills-tools-spec", "#{Random::Secure.hex(4)}", "sebas.db"]
  store = ::Sebas::Platform::Store::Store.new(db)
  Sebas::Tools::ToolContext.new(session, "local", "evt-1", store)
end

module Sebas
  describe "技能工具面（M7.4-WP2，#445）" do
    describe "工具声明（契约 §5 / §9）" do
      it "skills.list / skills.view 只读；skills.manage 是不可逆（进 L3 审批门）" do
        list = Tools::SkillsListTool.new("/tmp/x")
        view = Tools::SkillsViewTool.new("/tmp/x")
        _ = view
        manage = Tools::SkillsManageTool.new("/tmp/x")

        list.side_effect.should eq(Tools::SideEffect::ReadOnly)
        # view 会写 .usage.json 计数（#444），因此不能声明成 ReadOnly——\n        # 那会让"只读工具"产生未记账的写副作用（Executor 对 ReadOnly 不入账）。\n        view.side_effect.should eq(Tools::SideEffect::FileWrite)
        # §9「技能不能绕过审批」：写面必须走 L3 审批，不能声明成普通 FileWrite
        manage.side_effect.should eq(Tools::SideEffect::Irreversible)
        manage.risk.should eq(Tools::Risk::High)
        manage.replay.should eq(Tools::ReplaySemantics::Effectful)
      end

      it "default_registry 注册三件技能工具（tools.allow 裁剪前就位）" do
        registry = Tools.default_registry(Channels::Registry.new)
        registry.find("skills.list").should_not be_nil
        registry.find("skills.view").should_not be_nil
        registry.find("skills.manage").should_not be_nil
      end

      it "无技能库时 register_skills_tools 仍注册，调用明确报未配置（不是静默消失）" do
        registry = Tools::Registry.new
        Tools.register_skills_tools(registry, nil)
        registry.names.sort.should eq(["skills.list", "skills.manage", "skills.view"])

        ctx = tool_ctx
        Tools::SkillsListTool.new(nil).run(JSON.parse("{}"), ctx).output.should contain("no skills library")
        Tools::SkillsManageTool.new(nil).run(JSON.parse("{}"), ctx).error.to_s.should contain("no skills library")
      end
    end

    describe "skills.list / skills.view" do
      it "list 只给索引（名称/描述/角色），不返回正文" do
        root = skills_tool_dir("list")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([Agents::Skills::Op.new(op: "create", name: "triage",
          description: "Sort the inbox", body: "SECRET BODY", role: "researcher")], "spec@local")

        result = Tools::SkillsListTool.new(root.to_s).run(JSON.parse("{}"), tool_ctx)
        result.ok?.should be_true
        result.output.should contain("triage")
        result.output.should contain("Sort the inbox")
        result.output.should contain("role:researcher")
        result.output.should_not contain("SECRET BODY")
        FileUtils.rm_rf(root)
      end

      it "view 取正文；file 参数读 references/；非法名/穿越被拒" do
        root = skills_tool_dir("view")
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([Agents::Skills::Op.new(op: "create", name: "triage",
          description: "d", body: "PROCEDURE BODY")], "spec@local")
        mgr.commit([Agents::Skills::Op.new(op: "write_file", name: "triage",
          path: "references/notes.md", content: "NOTES")], "spec@local")
        tool = Tools::SkillsViewTool.new(root.to_s)
        ctx = tool_ctx

        tool.run(JSON.parse({"name" => "triage"}.to_json), ctx).output.should contain("PROCEDURE BODY")
        tool.run(JSON.parse({"name" => "triage", "file" => "references/notes.md"}.to_json), ctx)
          .output.should eq("NOTES")

        # 穿越与不存在的名字：报错不抛
        tool.run(JSON.parse({"name" => "triage", "file" => "references/../../../etc/passwd"}.to_json), ctx)
          .ok?.should be_false
        tool.run(JSON.parse({"name" => "../escape"}.to_json), ctx).ok?.should be_false
        tool.run(JSON.parse({"name" => "missing"}.to_json), ctx).ok?.should be_false
        FileUtils.rm_rf(root)
      end
    end

    describe "skills.manage" do
      it "批量 create 成功并返回每条明细" do
        root = skills_tool_dir("manage-ok")
        tool = Tools::SkillsManageTool.new(root.to_s)
        args = JSON.parse({"operations" => [
          {"op" => "create", "name" => "one", "description" => "d1", "body" => "b1"},
          {"op" => "create", "name" => "two", "description" => "d2", "body" => "b2"},
        ]}.to_json)
        result = tool.run(args, tool_ctx)
        result.ok?.should be_true
        result.output.should contain("applied 2 operation(s)")
        Dir.exists?(root / "one").should be_true
        Dir.exists?(root / "two").should be_true
        FileUtils.rm_rf(root)
      end

      it "参数形状错误整体拒绝（不是跳过坏条目继续做）" do
        root = skills_tool_dir("manage-shape")
        tool = Tools::SkillsManageTool.new(root.to_s)
        ctx = tool_ctx

        tool.run(JSON.parse("{}"), ctx).error.to_s.should contain("requires a non-empty operations array")
        tool.run(JSON.parse({"operations" => [] of String}.to_json), ctx).error.to_s.should contain("non-empty")
        tool.run(JSON.parse({"operations" => "x"}.to_json), ctx).error.to_s.should contain("must be an array")
        tool.run(JSON.parse({"operations" => [{"op" => "create"}]}.to_json), ctx)
          .error.to_s.should contain("requires name")
        tool.run(JSON.parse({"operations" => [{"name" => "a"}]}.to_json), ctx)
          .error.to_s.should contain("requires op")
        FileUtils.rm_rf(root)
      end

      it "业务校验失败返回 error 而不是抛异常（工具面不炸 turn）" do
        root = skills_tool_dir("manage-err")
        tool = Tools::SkillsManageTool.new(root.to_s)
        ctx = tool_ctx
        # 非法名称
        result = tool.run(JSON.parse({"operations" => [
          {"op" => "create", "name" => "BadName", "description" => "d", "body" => "b"},
        ]}.to_json), ctx)
        result.ok?.should be_false
        result.error.to_s.should contain("invalid skill name")
        # 凭据内容
        result = tool.run(JSON.parse({"operations" => [
          {"op" => "create", "name" => "leaky", "description" => "d",
           "body" => "AKIAIOSFODNN7EXAMPLE"},
        ]}.to_json), ctx)
        result.ok?.should be_false
        result.error.to_s.should contain("credential")
        FileUtils.rm_rf(root)
      end

      it "审计记录操作者为会话+账号（可追溯，不含个人信息）" do
        root = skills_tool_dir("manage-audit")
        tool = Tools::SkillsManageTool.new(root.to_s)
        ctx = tool_ctx("agent:main:local:tui:abc")
        tool.run(JSON.parse({"operations" => [
          {"op" => "create", "name" => "audited", "description" => "d", "body" => "b"},
        ]}.to_json), ctx)

        ledger = root / Agents::Skills::Manager::LEDGER_FILE
        File.read(ledger).should contain("agent:main:local:tui:abc@local")
        FileUtils.rm_rf(root)
      end
    end
  end
end
