require "spec"
require "file_utils"
require "json"
require "../../src/agents/skills/curator"
require "../../src/agents/skills/manage"

# M7.4-WP4（#444）usage sidecar 与 curator 治理。
# 契约 docs/design/proposals/skill-sedimentation.md §8、§9、§10.5。
def skills_usage_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-skills-usage-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  dir
end

private def backdate_usage(path : Path, name : String, at : String = "2020-01-01T00:00:00Z") : Nil
  raw = JSON.parse(File.read(path))
  skills = raw["skills"].as_h
  entry = skills[name].as_h
  entry["last_activity_at"] = JSON::Any.new(at)
  skills[name] = JSON::Any.new(entry)
  rebuilt = {"schema" => raw["schema"], "skills" => JSON::Any.new(skills)}
  File.write(path, JSON::Any.new(rebuilt).to_json)
end

private def usage_skill(root : Path, name : String, body : String = "1. step",
                        extra_frontmatter : String = "") : Nil
  dir = root / name
  Dir.mkdir_p(dir)
  front = "name: #{name}\ndescription: d"
  front += "\n#{extra_frontmatter}" unless extra_frontmatter.empty?
  File.write(dir / "SKILL.md", "---\n#{front}\n---\n\n#{body}")
end

module Sebas
  describe "技能 usage 与 curator 治理（M7.4-WP4 #444）" do
    describe "usage 计数（§8 / 验收 1）" do
      it "use / view / patch 分别计数并刷新 last_activity_at" do
        root = skills_usage_dir("counts")
        usage_skill(root, "triage")
        store = Agents::Skills::UsageStore.new(root)

        store.record("triage", "use")
        store.record("triage", "use")
        store.record("triage", "view")
        store.record("triage", "patch")

        stats = Agents::Skills::UsageStore.new(root).get("triage")
        stats.use_count.should eq(2)
        stats.view_count.should eq(1)
        stats.patch_count.should eq(1)
        stats.last_activity_at.should_not be_nil
        FileUtils.rm_rf(root)
      end

      it "sidecar 是合法 JSON，含 schema 与 skills 两块" do
        root = skills_usage_dir("json-shape")
        usage_skill(root, "triage")
        Agents::Skills::UsageStore.new(root).record("triage", "use")

        raw = JSON.parse(File.read(root / Agents::Skills::UsageStore::USAGE_FILE))
        raw["schema"].as_i.should eq(Agents::Skills::UsageStore::SCHEMA_VERSION)
        raw["skills"]["triage"]["use_count"].as_i.should eq(1)
        FileUtils.rm_rf(root)
      end

      it "未记录过的技能返回零值（不伪造证据）" do
        root = skills_usage_dir("unknown")
        usage_skill(root, "triage")
        stats = Agents::Skills::UsageStore.new(root).get("never-seen")
        stats.use_count.should eq(0)
        stats.view_count.should eq(0)
        stats.patch_count.should eq(0)
        stats.last_activity_at.should be_nil
        FileUtils.rm_rf(root)
      end

      it "并发写入不丢计数（同进程 Mutex + 跨进程锁文件）" do
        root = skills_usage_dir("concurrent")
        usage_skill(root, "triage")
        store = Agents::Skills::UsageStore.new(root)

        channel = Channel(Nil).new
        20.times do
          spawn do
            store.record("triage", "use")
            channel.send(nil)
          end
        end
        20.times { channel.receive }

        stats = Agents::Skills::UsageStore.new(root).get("triage")
        stats.use_count.should eq(20)
        FileUtils.rm_rf(root)
      end

      it "sidecar 损坏时 fail-open 为空表，不抛异常" do
        root = skills_usage_dir("corrupt")
        usage_skill(root, "triage")
        File.write(root / Agents::Skills::UsageStore::USAGE_FILE, "{not valid json")
        store = Agents::Skills::UsageStore.new(root)

        store.all.should be_empty
        store.get("triage").use_count.should eq(0)
        # 损坏后**不重建**：拿空表覆盖会把原本的记录彻底抹掉（#444 整改）。
        # 计数失败只 WARN，原文件原样保留，等人工处理。
        store.record("triage", "use")
        File.read(root / Agents::Skills::UsageStore::USAGE_FILE).should eq("{not valid json")
        Agents::Skills::UsageStore.new(root).get("triage").use_count.should eq(0)
        FileUtils.rm_rf(root)
      end
    end

    describe "curator 决策（§8 / 验收 2、4）" do
      it "超过阈值的未使用技能成为 stale 候选" do
        root = skills_usage_dir("stale")
        usage_skill(root, "old")
        store = Agents::Skills::UsageStore.new(root)
        store.record("old", "use")
        # 手工把时间戳改到很久以前
        path = root / Agents::Skills::UsageStore::USAGE_FILE
        backdate_usage(path, "old")

        curator = Agents::Skills::Curator.new(root, stale_after: (30 * 24 * 60 * 60).to_i64)
        curator.stale_candidates.should eq(["old"])
        FileUtils.rm_rf(root)
      end

      it "无 usage 证据的技能不算候选（缺证据 ≠ 未使用，§8 末段）" do
        root = skills_usage_dir("no-evidence")
        usage_skill(root, "fresh")
        # 完全没有 sidecar
        curator = Agents::Skills::Curator.new(root, stale_after: 1_i64)
        curator.stale_candidates.should be_empty
        FileUtils.rm_rf(root)
      end

      it "sidecar 损坏不触发自动归档（验收 4）" do
        root = skills_usage_dir("corrupt-no-archive")
        usage_skill(root, "triage")
        File.write(root / Agents::Skills::UsageStore::USAGE_FILE, "garbage")
        curator = Agents::Skills::Curator.new(root, stale_after: 1_i64)
        curator.stale_candidates.should be_empty
        FileUtils.rm_rf(root)
      end

      it "pin 阻止自动归档，但不阻止显式编辑（§9）" do
        root = skills_usage_dir("pin")
        usage_skill(root, "pinned", extra_frontmatter: "pin: true")
        store = Agents::Skills::UsageStore.new(root)
        store.record("pinned", "use")
        path = root / Agents::Skills::UsageStore::USAGE_FILE
        backdate_usage(path, "pinned")

        curator = Agents::Skills::Curator.new(root, stale_after: 1_i64)
        curator.stale_candidates.should be_empty # pin 拦住自动归档

        # pin 不阻止显式编辑
        mgr = Agents::Skills::Manager.new(root)
        mgr.commit([Agents::Skills::Op.new(op: "patch", name: "pinned", body: "x")], "spec@local")
        File.read(root / "pinned" / "SKILL.md").should contain("x")
        FileUtils.rm_rf(root)
      end

      it "lock 的技能同样不被自动归档（保守）" do
        root = skills_usage_dir("lock-stale")
        usage_skill(root, "locked", extra_frontmatter: "lock: true")
        store = Agents::Skills::UsageStore.new(root)
        store.record("locked", "use")
        path = root / Agents::Skills::UsageStore::USAGE_FILE
        backdate_usage(path, "locked")

        Agents::Skills::Curator.new(root, stale_after: 1_i64).stale_candidates.should be_empty
        FileUtils.rm_rf(root)
      end
    end

    describe "archive / restore（§9 / 验收 3）" do
      it "archive 只移动不删除，restore 能搬回且内容完整" do
        root = skills_usage_dir("lifecycle")
        usage_skill(root, "triage", body: "PROCEDURE BODY")
        curator = Agents::Skills::Curator.new(root)

        result = curator.archive("triage", "spec@local")
        result.ok.should be_true
        Dir.exists?(root / "triage").should be_false
        File.read(root / Agents::Skills::Manager::ARCHIVE_DIR / "triage" / "SKILL.md")
          .should contain("PROCEDURE BODY") # 内容还在
        curator.archived.should eq(["triage"])

        restored = curator.restore("triage", "spec@local")
        restored.ok.should be_true
        File.read(root / "triage" / "SKILL.md").should contain("PROCEDURE BODY")
        curator.archived.should be_empty
        FileUtils.rm_rf(root)
      end

      it "restore 拒绝覆盖同名新技能（§9）" do
        root = skills_usage_dir("restore-conflict")
        usage_skill(root, "triage", body: "OLD")
        curator = Agents::Skills::Curator.new(root)
        curator.archive("triage", "spec@local").ok.should be_true

        # 归档期间用户建了同名新技能
        usage_skill(root, "triage", body: "NEW")

        result = curator.restore("triage", "spec@local")
        result.ok.should be_false
        result.detail.should contain("refusing to overwrite")
        # 新技能没被覆盖
        File.read(root / "triage" / "SKILL.md").should contain("NEW")
        # 归档副本也还在
        File.read(root / Agents::Skills::Manager::ARCHIVE_DIR / "triage" / "SKILL.md").should contain("OLD")
        FileUtils.rm_rf(root)
      end

      it "restore 不存在的归档返回失败而不是抛异常" do
        root = skills_usage_dir("restore-missing")
        curator = Agents::Skills::Curator.new(root)
        result = curator.restore("nope", "spec@local")
        result.ok.should be_false
        result.detail.should contain("no archived skill")
        FileUtils.rm_rf(root)
      end

      it "restore 校验归档副本本身是合法技能" do
        root = skills_usage_dir("restore-invalid")
        archived = root / Agents::Skills::Manager::ARCHIVE_DIR / "broken"
        Dir.mkdir_p(archived)
        File.write(archived / "SKILL.md", "no frontmatter at all")
        result = Agents::Skills::Curator.new(root).restore("broken", "spec@local")
        result.ok.should be_false
        result.detail.should contain("invalid")
        # 没有把坏数据搬回活跃集
        Dir.exists?(root / "broken").should be_false
        FileUtils.rm_rf(root)
      end

      it "archive / restore 都写 ledger" do
        root = skills_usage_dir("ledger")
        usage_skill(root, "triage")
        curator = Agents::Skills::Curator.new(root)
        curator.archive("triage", "alice@local")
        curator.restore("triage", "bob@local")

        lines = File.read_lines(root / Agents::Skills::Manager::LEDGER_FILE)
        lines.size.should be >= 2
        actions = lines.map { |line| JSON.parse(line)["action"].as_s }
        actions.should contain("restore")
        content = lines.join("\n")
        content.should contain("alice@local")
        content.should contain("bob@local")
        FileUtils.rm_rf(root)
      end
    end

    describe "LLM 合并（§8）" do
      it "默认关闭" do
        root = skills_usage_dir("llm-merge")
        Agents::Skills::Curator.new(root).llm_merge_enabled?.should be_false
        FileUtils.rm_rf(root)
      end
    end
  end
end
