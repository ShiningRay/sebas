# spec-external-ok: 仅在临时目录读写本地记忆文件，不访问任何外部服务
require "spec"
require "file_utils"
require "random/secure"
require "../../src/agents/memory/memory"
require "../../src/agents/agents"

def memory_spec_dir(name : String) : Path
  dir = Path[Dir.tempdir, "sebas-memory-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  dir
end

module Sebas
  describe "五层记忆文件原语（M11.3-WP1 #956）" do
    it "E1 层闭集：五个层名与路径由单点解析，未知层被拒" do
      dir = memory_spec_dir("layers")
      begin
        ::Sebas::Agents::Memory::LAYERS.should eq(%w[soul memory user history note])
        ::Sebas::Agents::Memory.layer("soul").should eq(::Sebas::Agents::Memory::Layer::Soul)
        ::Sebas::Agents::Memory.layer("memory").should eq(::Sebas::Agents::Memory::Layer::Memory)
        ::Sebas::Agents::Memory.layer("user").should eq(::Sebas::Agents::Memory::Layer::User)
        ::Sebas::Agents::Memory.layer("history").should eq(::Sebas::Agents::Memory::Layer::History)
        ::Sebas::Agents::Memory.layer("note").should eq(::Sebas::Agents::Memory::Layer::Note)
        ::Sebas::Agents::Memory.layer("SOUL").should be_nil
        ::Sebas::Agents::Memory.layer("bogus").should be_nil
        expect_raises(::Sebas::Agents::Memory::InvalidLayerError) do
          ::Sebas::Agents::Memory.layer!("bogus")
        end

        ::Sebas::Agents::Memory.path(dir, ::Sebas::Agents::Memory::Layer::Soul).should eq(dir / "SOUL.md")
        ::Sebas::Agents::Memory.path(dir, ::Sebas::Agents::Memory::Layer::Memory).should eq(dir / "MEMORY.md")
        ::Sebas::Agents::Memory.path(dir, ::Sebas::Agents::Memory::Layer::User).should eq(dir / "USER.md")
        ::Sebas::Agents::Memory.path(dir, ::Sebas::Agents::Memory::Layer::History).should eq(dir / "HISTORY.md")
        ::Sebas::Agents::Memory.path(dir, ::Sebas::Agents::Memory::Layer::Note, "2026-12-24")
          .should eq(dir / "memory" / "2026-12-24.md")
        ::Sebas::Agents::Memory.path(dir, "note", "2024-02-29")
          .should eq(dir / "memory" / "2024-02-29.md")
        ::Sebas::Agents::Memory.path(dir, "soul").should eq(dir / "SOUL.md")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E1 缺失层读取返回空，不报错、不建文件或目录" do
      dir = memory_spec_dir("missing")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        ::Sebas::Agents::Memory::Layer.each do |layer|
          next if layer == ::Sebas::Agents::Memory::Layer::Note
          store.read(layer).should eq("")
          store.read?(layer).should be_nil
          store.exists?(layer).should be_false
        end
        store.read(::Sebas::Agents::Memory::Layer::Note, "2026-12-24").should eq("")
        store.exists?(::Sebas::Agents::Memory::Layer::Note, "2026-12-24").should be_false
        store.notes.should eq([] of String)
        Dir.children(dir).should be_empty
        Dir.exists?(dir / "memory").should be_false

        absent = dir / "not-created"
        absent_store = ::Sebas::Agents::Memory::Store.new(absent)
        absent_store.read(::Sebas::Agents::Memory::Layer::Soul).should eq("")
        Dir.exists?(absent).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "每日笔记文件名校验：严格 YYYY-MM-DD 与真实日期，拒绝路径穿越" do
      memory = ::Sebas::Agents::Memory
      memory.valid_note_date?("2026-12-24").should be_true
      memory.valid_note_date?("2024-02-29").should be_true
      memory.valid_note_date?("2026-02-29").should be_false
      memory.valid_note_date?("2026-13-01").should be_false
      memory.valid_note_date?("2026-1-1").should be_false
      memory.valid_note_date?("../SOUL").should be_false
      memory.valid_note_date?("2026-12-24.md").should be_false
      memory.parse_note_filename("2026-12-24.md").should eq("2026-12-24")
      memory.parse_note_filename("2026-02-30.md").should be_nil
      memory.parse_note_filename("notes.md").should be_nil
      memory.parse_note_filename("2026-12-24.txt").should be_nil

      dir = memory_spec_dir("note-validation")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        expect_raises(::Sebas::Agents::Memory::InvalidNoteDateError) do
          store.write_note("2026-02-30", "x")
        end
        expect_raises(::Sebas::Agents::Memory::InvalidNoteDateError) do
          store.write_note("../SOUL", "x")
        end
        expect_raises(::Sebas::Agents::Memory::InvalidNoteDateError) do
          store.read(::Sebas::Agents::Memory::Layer::Note, "2026-13-01")
        end
        expect_raises(::Sebas::Agents::Memory::InvalidNoteDateError) do
          memory.path(dir, ::Sebas::Agents::Memory::Layer::Note)
        end
        Dir.exists?(dir / "memory").should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "整写原子落盘：覆盖旧内容、无残留临时文件、POSIX 权限 0o600" do
      dir = memory_spec_dir("atomic")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        store.write_memory("first")
        store.write_memory("second")
        store.read(::Sebas::Agents::Memory::Layer::Memory).should eq("second")
        File.read(dir / "MEMORY.md").should eq("second")
        Dir.children(dir).should eq(["MEMORY.md"])

        store.write_soul("soul text")
        store.write_note("2026-12-24", "note body")
        store.read(::Sebas::Agents::Memory::Layer::Soul).should eq("soul text")
        store.read(::Sebas::Agents::Memory::Layer::Note, "2026-12-24").should eq("note body")
        File.read(dir / "memory" / "2026-12-24.md").should eq("note body")
        {% unless flag?(:windows) %}
          File.info(dir / "MEMORY.md").permissions.value.should eq(0o600)
          File.info(dir / "SOUL.md").permissions.value.should eq(0o600)
          File.info(dir / "memory" / "2026-12-24.md").permissions.value.should eq(0o600)
        {% end %}

        store.write(::Sebas::Agents::Memory::Layer::History, "history line")
        store.read(::Sebas::Agents::Memory::Layer::History).should eq("history line\n")
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "每日笔记列表：仅合法文件名、按日期倒序，缺失目录返回空" do
      dir = memory_spec_dir("notes")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        store.write_note("2026-12-23", "a")
        store.write_note("2026-12-24", "b")
        store.write_note("2026-12-22", "c")
        File.write(dir / "memory" / "notes.md", "ignored")
        File.write(dir / "memory" / "2026-02-30.md", "ignored")
        FileUtils.mkdir_p(dir / "memory" / "subdir")
        store.notes.should eq(["2026-12-24", "2026-12-23", "2026-12-22"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "HISTORY 追加与行数上限轮转：超上限丢最旧，条目归一化为单行" do
      dir = memory_spec_dir("history")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        store.append_history("a", max_lines: 3)
        store.append_history("b\ncontinued", max_lines: 3)
        store.append_history("c", max_lines: 3)
        store.read(::Sebas::Agents::Memory::Layer::History).should eq("a\nb continued\nc\n")
        store.append_history("d", max_lines: 3)
        store.read(::Sebas::Agents::Memory::Layer::History).should eq("b continued\nc\nd\n")
        File.read(dir / "HISTORY.md").lines.should eq(["b continued", "c", "d"])
        {% unless flag?(:windows) %}
          File.info(dir / "HISTORY.md").permissions.value.should eq(0o600)
        {% end %}
        expect_raises(::Sebas::Agents::Memory::MemoryError) { store.append_history("x", max_lines: 0) }
        expect_raises(::Sebas::Agents::Memory::MemoryError) { store.append_history("x", max_lines: -1) }
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "USER 写入口过滤敏感内容，回执只给条数与类别，不回显内容" do
      dir = memory_spec_dir("user-write")
      begin
        store = ::Sebas::Agents::Memory::Store.new(dir)
        content = "偏好简洁回复\napi_key=sk-secret-123\n身份证 110101199001011234\n手机 13800138000\n"
        result = store.write_user(content)
        result.removed.should eq(3)
        result.category_keys.should eq(["credential", "identity", "contact"])
        result.clean?.should be_false
        result.content.should eq("偏好简洁回复\n")
        written = store.read(::Sebas::Agents::Memory::Layer::User)
        written.should eq("偏好简洁回复\n")
        written.should_not contain("sk-secret-123")
        written.should_not contain("110101199001011234")
        written.should_not contain("13800138000")
        result.category_keys.join(",").should_not contain("sk-secret-123")

        via_layer = store.write(::Sebas::Agents::Memory::Layer::User, "安全条目\ntoken: abcdef\n")
        store.read(::Sebas::Agents::Memory::Layer::User).should eq("安全条目\n")
        via_layer.should be_nil
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "AgentInstance#memory_read / memory_write 委托同一实现，行为不变" do
      root = memory_spec_dir("agent-instance")
      begin
        registry = ::Sebas::Agents::AgentRegistry.new(root / "agents")
        agent = registry.get_or_create("worker")
        agent.memory_dir.should eq(root / "agents" / "worker")
        agent.memory_store.agent_dir.should eq(agent.memory_dir)
        agent.memory_read("SOUL.md").to_s.should contain("worker")
        agent.memory_read("MEMORY.md").should be_nil
        agent.memory_write("MEMORY.md", "memory entry")
        agent.memory_read("MEMORY.md").should eq("memory entry")
        agent.memory_store.read(::Sebas::Agents::Memory::Layer::Memory).should eq("memory entry")
        agent.memory_store.write_soul("updated soul")
        agent.reload_persona
        agent.persona.should eq("updated soul")
        agent.memory_read("UNKNOWN.md").should be_nil
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end
end
