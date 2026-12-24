# spec-external-ok: 仅在临时目录与临时 SQLite 中验证 HISTORY/每日笔记索引，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/agents/memory/memory"
require "../../src/platform/store/store"
require "../../src/tools/executor"
require "../../src/agents/reception/reception"

module Sebas
  describe "HISTORY 追加与每日笔记索引（M11.3-WP3 #958，E8/E9/E10）" do
    it "E8 HISTORY：一行含 RFC3339/渠道/目标，user 与 agent 各截前 N 字符，超上限丢最旧" do
      dir = Path[Dir.tempdir, "sebas-memory-history-spec", Random::Secure.hex(5)]
      FileUtils.mkdir_p(dir)
      begin
        settings = Agents::Memory::Settings::HistorySettings.new(3, 6)
        now = Time.utc(2026, 12, 24, 12, 0, 0)
        Agents::Memory::History.append(
          dir, "agent:main:acc-1:email:alice@example.com",
          "user text long", "agent reply long", settings, now)
        lines = File.read(dir / "HISTORY.md").lines
        lines.size.should eq(1)
        lines[0].should contain("2026-12-24T12:00:00Z")
        lines[0].should contain("channel=email")
        lines[0].should contain("peer=alice@example.com")
        lines[0].should contain("user=user t")
        lines[0].should contain("agent=agent")
        lines[0].should_not contain("user text long")
        lines[0].should_not contain("agent reply long")

        ["two", "three", "four"].each do |text|
          Agents::Memory::History.append(
            dir, "agent:main:acc-1:email:alice@example.com", text, text, settings, now)
        end
        lines = File.read(dir / "HISTORY.md").lines
        lines.size.should eq(3)
        lines[0].should contain("user=two")
        lines[2].should contain("user=four")
        lines.any?(&.includes?("user=user t")).should be_false
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E9 笔记索引：落盘即入 FTS5（kind=note/key=agent:date）、删除即移除、回填 memo 可重入" do
      root = Path[Dir.tempdir, "sebas-memory-notes-spec", Random::Secure.hex(5)]
      FileUtils.mkdir_p(root)
      store = Platform::Store::Store.new(root / "sebas.db")
      begin
        agents_root = root / "agents"
        memory_dir = agents_root / "main" / "memory"
        FileUtils.mkdir_p(memory_dir)
        File.write(memory_dir / "2026-12-24.md", "alpha daily note")
        File.write(memory_dir / "notes.md", "invalid filename")
        FileUtils.mkdir_p(memory_dir / "subdir")
        File.write(memory_dir / "subdir" / "2026-12-23.md", "nested ignored")

        indexed = Agents::Memory::Notes.backfill(store, agents_root, ["main"])
        indexed.should eq(1)
        store.memo_get(Agents::Memory::Notes::BACKFILL_MEMO).should_not be_nil
        rows = store.search_memory("alpha", kind: "note")
        rows.size.should eq(1)
        rows[0].kind.should eq("note")
        rows[0].key.should eq("main:2026-12-24")
        rows[0].body.should eq("alpha daily note")
        store.search_memory("nested", kind: "note").should be_empty

        # memo 命中：再次回填不重复/不重新扫描（幂等）。
        Agents::Memory::Notes.backfill(store, agents_root, ["main"]).should eq(0)

        watcher = Agents::Memory::NotesWatcher.new(store, agents_root, ["main"], 20.milliseconds)
        File.write(memory_dir / "2026-12-23.md", "beta second note")
        watcher.poll_once
        store.search_memory("beta", kind: "note").size.should eq(1)

        File.write(memory_dir / "2026-12-24.md", "gamma updated note")
        watcher.poll_once
        store.search_memory("alpha", kind: "note").should be_empty
        store.search_memory("gamma", kind: "note").size.should eq(1)

        File.delete(memory_dir / "2026-12-23.md")
        watcher.poll_once
        store.search_memory("beta", kind: "note").should be_empty
        store.memory_keys("note", "main:").should eq(["main:2026-12-24"])

        # 启动回填对陈旧索引同样清理（使用新 memo 键重扫）。
        File.delete(memory_dir / "2026-12-24.md")
        Agents::Memory::Notes.backfill(store, agents_root, ["main"], "test:notes:backfill:retry").should eq(0)
        store.search_memory("gamma", kind: "note").should be_empty
        store.memory_keys("note", "main:").should be_empty
      ensure
        store.close
        FileUtils.rm_rf(root)
      end
    end

    it "E10 归属过滤：模型侧 memory.search 只命中本 Agent 的 note；非 note 保留；reception 无 memory.search" do
      root = Path[Dir.tempdir, "sebas-memory-owner-spec", Random::Secure.hex(5)]
      FileUtils.mkdir_p(root)
      store = Platform::Store::Store.new(root / "sebas.db")
      begin
        store.index_memory("note", "main:2026-12-24", "main-only secret")
        store.index_memory("note", "writer:2026-12-24", "writer-only secret")
        store.index_memory("memory", "MEMORY.md", "shared memory fact")
        tool = Tools::MemorySearchTool.new
        ctx = Tools::ToolContext.new("agent:main:acc:email:peer", "acc", "evt", store)

        out = tool.run(JSON.parse(%({"query":"secret"})), ctx)
        out.ok?.should be_true
        out.output.should contain("main-only secret")
        out.output.should_not contain("writer-only secret")

        filtered = tool.run(JSON.parse(%({"query":"secret","kind":"note"})), ctx)
        filtered.output.should contain("main-only secret")
        filtered.output.should_not contain("writer-only secret")

        non_note = tool.run(JSON.parse(%({"query":"shared","kind":"memory"})), ctx)
        non_note.output.should contain("shared memory fact")

        store.search_memory("secret", owner_agent: "main").map(&.key).should eq(["main:2026-12-24"])
        store.search_memory("secret", kind: "note", owner_agent: "writer").map(&.key).should eq(["writer:2026-12-24"])

        # LIKE 通配符不得让含下划线的 agent_id 越权命中其他 Agent 的笔记。
        store.index_memory("note", "main_agent:2026-12-24", "underscore secret")
        store.index_memory("note", "mainXagent:2026-12-24", "wildcard secret")
        ctx2 = Tools::ToolContext.new("agent:main_agent:acc:email:peer", "acc", "evt", store)
        underscore_out = tool.run(JSON.parse(%({"query":"secret","kind":"note"})), ctx2)
        underscore_out.output.should contain("underscore secret")
        underscore_out.output.should_not contain("wildcard secret")

        Agents::Reception::READ_ONLY_TOOLS.includes?("memory.search").should be_false
      ensure
        store.close
        FileUtils.rm_rf(root)
      end
    end
  end
end
