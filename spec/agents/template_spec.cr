require "spec"
require "file_utils"
require "log/spec"
require "../../src/agents/agents"
require "../../src/agents/template_library"
require "../../src/platform/config/schema"
require "../../src/agents/skills/skills"

def skill_dir(name : String, frontmatter : String, body : String) : Path
  dir = Path[Dir.tempdir, "sebas-skill-role-spec", "#{name}-#{Random::Secure.hex(4)}", name]
  FileUtils.mkdir_p(dir)
  File.write(dir / "SKILL.md", "---\n#{frontmatter}\n---\n#{body}")
  dir.parent
end

module Sebas
  describe "Agent 模板克隆（M4.4-WP2）" do
    it "clone_from_template：目录克隆 + 人格 patch 一次成型" do
      dir = Path[Dir.tempdir, "sebas-template-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir / "agents")
      registry = ::Sebas::Agents::AgentRegistry.new(dir / "agents")
      # 模板 agent 建档（SOUL.md + 记忆文件）
      template = registry.get_or_create("research-template")
      template.memory_write("MEMORY.md", "template memory")
      template.persona.should contain("research-template")

      # 克隆 + patch 一次成型
      result = registry.clone_from_template("research-template", "research-alpha",
        persona_patch: "You specialize in fast research sprints.")
      clone = result.instance
      clone.id.should eq("research-alpha")
      result.source.should eq("directory")                        # 无 library 注入回退 agents_root
      clone.persona.should contain("research-template")           # 模板人格基底（patch 为追加段）
      clone.persona.should contain("Persona Patch")               # patch 段
      clone.persona.should contain("fast research sprints")       # patch 内容
      clone.memory_read("MEMORY.md").should eq("template memory") # 目录克隆

      # 幂等：克隆后 get_or_create 命中同一实例
      again = registry.get_or_create("research-alpha")
      again.persona.should eq(clone.persona)
      # 模板不受影响
      template.memory_read("MEMORY.md").should eq("template memory")
    end

    it "模板不存在 / 目标已存在：报错可读（RegistryError）" do
      dir = Path[Dir.tempdir, "sebas-template-spec2", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir / "agents")
      registry = ::Sebas::Agents::AgentRegistry.new(dir / "agents")
      registry.get_or_create("existing")

      ex = expect_raises(::Sebas::Agents::RegistryError) do
        registry.clone_from_template("no-such-template", "new-one")
      end
      ex.message.as(String).should contain("template agent not found")

      ex2 = expect_raises(::Sebas::Agents::RegistryError) do
        registry.clone_from_template("existing", "existing")
      end
      ex2.message.as(String).should contain("agent already exists")
    end
  end

  describe "Agent 元数据固化（M4x-WP2，#148）" do
    it "AgentInstance 携带 category/tags，registry 首建固化、热更新不刷新存量" do
      dir = Path[Dir.tempdir, "sebas-agent-meta-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir / "agents")
      registry = ::Sebas::Agents::AgentRegistry.new(dir / "agents")

      # 显式元数据：首建时固化进实例
      writer = registry.get_or_create("writer", category: "writing", tags: ["drafting", "english"])
      writer.category.should eq("writing")
      writer.tags.should eq(["drafting", "english"])

      # 缺省：category nil / tags []
      plain = registry.get_or_create("plain")
      plain.category.should be_nil
      plain.tags.should eq([] of String)

      # 首建固化：同 id 再 get_or_create 传新元数据不刷新已存在实例（幂等命中）
      again = registry.get_or_create("writer", category: "ops", tags: ["oncall"])
      again.should be(writer)
      again.category.should eq("writing")
      again.tags.should eq(["drafting", "english"])

      # 防御性拷贝：调用方后续改动原数组不渗入实例
      external = ["drafting", "english"]
      mutated = registry.get_or_create("frozen", tags: external)
      external << "late-change"
      mutated.tags.should eq(["drafting", "english"])
    end
  end

  describe "SKILL.md frontmatter 角色卡挂点（M4.4-WP2）" do
    it "frontmatter role 字段解析（角色卡挂点）" do
      root = skill_dir("research-sprint", "name: research-sprint\nrole: researcher\ndescription: fast research", "sprint instructions")
      skills, _errors = ::Sebas::Agents::Skills.load_dir(root)
      skills.size.should eq(1)
      skills[0].role.should eq("researcher")
    end

    it "render(role:) 仅注入通用技能与匹配角色卡（无匹配角色卡不注入）" do
      generic = ::Sebas::Agents::Skills::Skill.new("generic", "", "generic body", "/x", nil)
      researcher = ::Sebas::Agents::Skills::Skill.new("sprint", "", "sprint body", "/x", "researcher")
      ops = ::Sebas::Agents::Skills::Skill.new("ops-card", "", "ops body", "/x", "ops")

      rendered = ::Sebas::Agents::Skills.render([generic, researcher, ops], role: "researcher")
      rendered.should contain("generic body")
      rendered.should contain("sprint body")
      rendered.should_not contain("ops body")

      # role=nil 全量注入（现状回归）
      all = ::Sebas::Agents::Skills.render([generic, researcher, ops])
      all.should contain("sprint body")
      all.should contain("ops body")
    end
  end
end

def make_template(root : Path, id : String, meta : String? = nil) : Nil
  FileUtils.mkdir_p(root / id)
  File.write(root / id / "SOUL.md", "# #{id}" + "\n" + "template body" + "\n")
  File.write(root / id / "template.yml", meta) if meta
end

describe "模板库根与治理字段（M10.5-WP2 #917，契约 §4.2）" do
  it "E1：entries 解析治理字段；template.yml 缺失按缺省容错；根不存在空库" do
    root = Path[Dir.tempdir, "sebas-tlib-spec", Random::Secure.hex(4)]
    FileUtils.mkdir_p(root / "agents")
    library = ::Sebas::Agents::TemplateLibrary.new(root / "templates", root / "agents")
    library.ids.should be_empty # 根不存在视为空库

    FileUtils.mkdir_p(root / "templates")
    make_template(root / "templates", "web-writer",
      "template_version: v2" + "\n" + "description: web writing card" + "\n" + "deprecated: false" + "\n")
    make_template(root / "templates", "legacy")
    library.ids.should eq(["legacy", "web-writer"])
    entries = library.entries
    web = entries.find { |e| e.id == "web-writer" }.should_not be_nil
    web.template_version.should eq("v2")
    web.description.should eq("web writing card")
    web.deprecated.should be_false
    legacy = entries.find { |e| e.id == "legacy" }.should_not be_nil
    legacy.template_version.should eq("v0") # 缺省容错
    legacy.description.should be_empty
    legacy.deprecated.should be_false
    FileUtils.rm_rf(root)
  end

  it "E2：双源解析 library 优先回退 directory；克隆回执标基底来源；两处皆无报错" do
    root = Path[Dir.tempdir, "sebas-tlib-spec2", Random::Secure.hex(4)]
    FileUtils.mkdir_p(root / "agents")
    registry = ::Sebas::Agents::AgentRegistry.new(root / "agents")
    library = ::Sebas::Agents::TemplateLibrary.new(root / "templates", root / "agents")
    FileUtils.mkdir_p(root / "templates")
    make_template(root / "templates", "web-writer")
    registry.get_or_create("proto-agent") # agents_root 现有目录（回退源）

    # library 基底：模板库优先
    from_lib = library.resolve("web-writer").should_not be_nil
    from_lib.source.should eq("library")
    r1 = registry.clone_from_template("web-writer", "writer-a", library: library)
    r1.source.should eq("library")
    File.exists?(root / "agents" / "writer-a" / "SOUL.md").should be_true

    # directory 基底：模板库无该 id 回退 agents_root
    from_dir = library.resolve("proto-agent").should_not be_nil
    from_dir.source.should eq("directory")
    r2 = registry.clone_from_template("proto-agent", "writer-b", library: library)
    r2.source.should eq("directory")

    # 两处皆无：可读报错
    ex = expect_raises(::Sebas::Agents::RegistryError) do
      registry.clone_from_template("no-such", "writer-c", library: library)
    end
    ex.message.as(String).should contain("template agent not found")
    FileUtils.rm_rf(root)
  end

  it "E4：library 基底克隆产物剥离 template.yml（实例目录不进模板清单）" do
    root = Path[Dir.tempdir, "sebas-tlib-spec3", Random::Secure.hex(4)]
    FileUtils.mkdir_p(root / "agents")
    registry = ::Sebas::Agents::AgentRegistry.new(root / "agents")
    library = ::Sebas::Agents::TemplateLibrary.new(root / "templates", root / "agents")
    FileUtils.mkdir_p(root / "templates")
    make_template(root / "templates", "meta-card", "template_version: v1\n")
    registry.clone_from_template("meta-card", "inst-a", library: library)
    File.exists?(root / "templates" / "meta-card" / "template.yml").should be_true # 模板不动
    File.exists?(root / "agents" / "inst-a" / "template.yml").should be_false      # 产物剥离
    library.ids.should eq(["meta-card"])                                           # 实例不进清单
    FileUtils.rm_rf(root)
  end

  it "E14：template.yml 按 AMF 模板容错档解析，接受治理字段与可选实例化缺省" do
    root = Path[Dir.tempdir, "sebas-tlib-amf-spec", Random::Secure.hex(4)]
    FileUtils.mkdir_p(root / "agents")
    library = ::Sebas::Agents::TemplateLibrary.new(root / "templates", root / "agents")
    FileUtils.mkdir_p(root / "templates")
    make_template(root / "templates", "amf-writer", <<-YAML)
      amf: v1
      id: amf-writer
      template_version: v3
      description: AMF writing card
      deprecated: true
      model: gpt-test
      provider: relay
      display_name: AMF Writer
      tags: [writing, review]
      category: writing
      YAML
    # 缺 amf 键保持 M10.5 容错：按 v1 解析，治理字段仍走缺省。
    make_template(root / "templates", "legacy-card", "id: legacy-card\n")

    library.ids.should eq(["amf-writer", "legacy-card"])
    entries = library.entries
    writer = entries.find { |e| e.id == "amf-writer" }.should_not be_nil
    writer.template_version.should eq("v3")
    writer.description.should eq("AMF writing card")
    writer.deprecated.should be_true
    legacy = entries.find { |e| e.id == "legacy-card" }.should_not be_nil
    legacy.template_version.should eq("v0")
    legacy.description.should be_empty
    legacy.deprecated.should be_false
    FileUtils.rm_rf(root)
  end

  it "E14：非法 AMF 与内联人格条目被 templates.list 剔除并各记一条 warn" do
    root = Path[Dir.tempdir, "sebas-tlib-amf-invalid-spec", Random::Secure.hex(4)]
    FileUtils.mkdir_p(root / "agents")
    library = ::Sebas::Agents::TemplateLibrary.new(root / "templates", root / "agents")
    FileUtils.mkdir_p(root / "templates")
    make_template(root / "templates", "good-card", "amf: v1\nid: good-card\n")
    make_template(root / "templates", "bad-version", "amf: v2\nid: bad-version\n")
    make_template(root / "templates", "inline-persona", "amf: v1\nid: inline-persona\npersona: hello\n")
    make_template(root / "templates", "unknown-key", "amf: v1\nid: unknown-key\nsurprise: true\n")
    make_template(root / "templates", "wrong-id", "amf: v1\nid: another-id\n")

    ::Log.capture("sebas", :warn) do |logs|
      library.ids.should eq(["good-card"])
      library.entries.map(&.id).should eq(["good-card"])
      logs.check(:warn, /template\.yml invalid:.*bad-version.*entry skipped/)
      logs.check(:warn, /template\.yml invalid:.*inline-persona.*SOUL\.md.*entry skipped/)
      logs.check(:warn, /template\.yml invalid:.*unknown-key.*entry skipped/)
      logs.check(:warn, /template\.yml invalid:.*wrong-id.*entry skipped/)
      logs.empty
    end
    FileUtils.rm_rf(root)
  end

  it "E14：仓库示例模板以 AMF 语法解析" do
    root = Path[__DIR__, "..", "..", "examples", "templates"].expand
    library = ::Sebas::Agents::TemplateLibrary.new(root, root)
    entries = library.entries
    entries.map(&.id).should eq(["code-reviewer", "release-engineer"])
    entries.map(&.template_version).should eq(["v1", "v1"])
    entries.map(&.deprecated).should eq([false, false])
  end
end
