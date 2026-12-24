# frozen_string_literal: true

# spec-external-ok: 隔离实例验收，仅在临时目录、临时 SQLite 与本地假 SMTP 运行，不访问外部服务
require "spec"
require "file_utils"
require "json"
require "random/secure"
require "../../src/sebas"
require "../support/m11_3_acceptance_support"

module Sebas
  describe "M11.3 Agent 记忆分层独立验收（#962，隔离实例）" do
    it "E1 层闭集、路径单点、缺失读取不建文件、整写覆盖与原子落盘" do
      dir = M113Acc.tmp_dir("e1")
      begin
        memory = ::Sebas::Agents::Memory
        ::Sebas::Agents::Memory::LAYERS.should eq(%w[soul memory user history note])
        {"soul"    => ::Sebas::Agents::Memory::Layer::Soul,
         "memory"  => ::Sebas::Agents::Memory::Layer::Memory,
         "user"    => ::Sebas::Agents::Memory::Layer::User,
         "history" => ::Sebas::Agents::Memory::Layer::History,
         "note"    => ::Sebas::Agents::Memory::Layer::Note}.each do |name, layer|
          memory.layer(name).should eq(layer)
        end
        memory.layer("SOUL").should be_nil
        memory.layer("bogus").should be_nil
        expect_raises(::Sebas::Agents::Memory::InvalidLayerError) { memory.layer!("bogus") }
        memory.valid_note_date?("2026-12-24").should be_true
        memory.valid_note_date?("2026-02-29").should be_false
        memory.parse_note_filename("../SOUL.md").should be_nil
        memory.valid_note_date?("2026-1-1").should be_false

        memory.path(dir, "soul").should eq(dir / "SOUL.md")
        memory.path(dir, "memory").should eq(dir / "MEMORY.md")
        memory.path(dir, "user").should eq(dir / "USER.md")
        memory.path(dir, "history").should eq(dir / "HISTORY.md")
        memory.path(dir, "note", "2026-12-24").should eq(dir / "memory" / "2026-12-24.md")

        absent = dir / "absent"
        store = ::Sebas::Agents::Memory::Store.new(absent)
        {"soul"    => ::Sebas::Agents::Memory::Layer::Soul,
         "memory"  => ::Sebas::Agents::Memory::Layer::Memory,
         "user"    => ::Sebas::Agents::Memory::Layer::User,
         "history" => ::Sebas::Agents::Memory::Layer::History}.each do |_name, layer|
          store.read(layer).should eq("")
          store.read?(layer).should be_nil
          store.exists?(layer).should be_false
        end
        store.read(::Sebas::Agents::Memory::Layer::Note, "2026-12-24").should eq("")
        store.notes.should eq([] of String)
        Dir.exists?(absent).should be_false

        present = ::Sebas::Agents::Memory::Store.new(dir)
        present.write_soul("soul-v1")
        present.write_memory("memory-v1")
        present.write_user("user-v1")
        present.write_note("2026-12-24", "note-v1")
        File.read(dir / "SOUL.md").should eq("soul-v1")
        File.read(dir / "MEMORY.md").should eq("memory-v1")
        File.read(dir / "USER.md").should eq("user-v1")
        File.read(dir / "memory" / "2026-12-24.md").should eq("note-v1")
        present.write_memory("memory-v2")
        File.read(dir / "MEMORY.md").should eq("memory-v2")
        Dir.children(dir).all? { |entry| !entry.starts_with?(".") }.should be_true
        present.notes.should eq(["2026-12-24"])
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    it "E2/E3/E6 双 Agent 注入、缺失层不出现、手改下一 turn 生效且不写 transcript" do
      home = M113Acc.tmp_dir("e2-home")
      dir = M113Acc.tmp_dir("e2-gateway")
      M113Acc.write_skill(home, "triage", "邮件分诊")
      M113Acc.write_memory(dir, "main", soul: "soul-main-e2", memory: "memory-main-e2",
        user: "user-main-e2")
      M113Acc.write_memory(dir, "writer", soul: "soul-writer-e3")
      providers = {
        "fake/main"   => M113Provider.new("fake/main", ["main reply 1", "main reply 2"]),
        "fake/writer" => M113Provider.new("fake/writer", ["writer reply"]),
      }
      config = M113Acc.email_config(
        gateway_memory: ["    inject: { soul: 4000, memory: 2000, user: 1000 }"])
      begin
        M113Acc.with_gateway(config, dir, providers, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e2-1", "alice@example.com", "first main input")
          M113Acc.turn(gateway, "acc-e3-1", "bob@example.com", "writer input")
          File.write(dir / "agents" / "main" / "MEMORY.md", "memory-updated-e6")
          M113Acc.turn(gateway, "acc-e6-2", "alice@example.com", "second main input")

          main = providers["fake/main"]
          writer = providers["fake/writer"]
          main.calls.size.should eq(2)
          writer.calls.size.should eq(1)

          system = main.calls[0].first
          system.role.should eq("system")
          content = system.content
          soul_i = content.index!("## SOUL")
          memory_i = content.index!("## MEMORY")
          user_i = content.index!("## USER")
          skills_i = content.index!("## Skills index")
          tools_i = content.index!("You can call tools")
          soul_i.should be < memory_i
          memory_i.should be < user_i
          user_i.should be < skills_i
          skills_i.should be < tools_i
          content.should contain("soul-main-e2")
          content.should contain("memory-main-e2")
          content.should contain("user-main-e2")
          content.should contain("- triage: 邮件分诊")
          content.should_not contain("BODY NOT INJECTED")

          writer_content = writer.calls[0].first.content
          writer_content.should contain("## SOUL")
          writer_content.should contain("soul-writer-e3")
          writer_content.should_not contain("## MEMORY")
          writer_content.should_not contain("## USER")

          second = main.calls[1].first.content
          second.should contain("memory-updated-e6")
          second.should_not contain("memory-main-e2")
          second.should contain("soul-main-e2")

          transcript = gateway.store.transcripts("agent:main:test-acc:email:alice@example.com")
            .map(&.content).join("\n")
          transcript.should contain("first main input")
          transcript.should contain("main reply 1")
          transcript.should_not contain("## SOUL")
          transcript.should_not contain("soul-main-e2")
          transcript.should_not contain("memory-main-e2")
          transcript.should_not contain("user-main-e2")
        end
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end

    it "E4 预算：超限层保留头部并标注截断，预算 0 不设限" do
      home = M113Acc.tmp_dir("e4-home")
      dir = M113Acc.tmp_dir("e4-gateway")
      M113Acc.write_memory(dir, "main", soul: "一二三四五六", memory: "memory-full-content",
        user: "user-full-content")
      provider = M113Provider.new("fake/main", ["final"])
      providers = {"fake/main" => provider}
      config = M113Acc.email_config(
        gateway_memory: ["    inject: { soul: 3, memory: 0, user: 0 }"],
        include_writer: false)
      begin
        M113Acc.with_gateway(config, dir, providers, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e4-1", "alice@example.com", "budget input")
          content = provider.calls.first.first.content
          content.should contain("## SOUL\n\n一二三\n[truncated: 3 estimated tokens omitted]")
          content.should_not contain("一二三四五六")
          content.should contain("## MEMORY\n\nmemory-full-content")
          content.should contain("## USER\n\nuser-full-content")
          content.scan("[truncated:").size.should eq(1)
        end
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end

    it "E5/No-Go 关闭注入对照：inject.enabled=false 时 system 与无记忆基线逐字节一致" do
      home = M113Acc.tmp_dir("e5-home")
      off_dir = M113Acc.tmp_dir("e5-off")
      base_dir = M113Acc.tmp_dir("e5-base")
      M113Acc.write_skill(home, "triage", "邮件分诊")
      M113Acc.write_memory(off_dir, "main", soul: "soul-off", memory: "memory-off",
        user: "user-off")
      off_provider = M113Provider.new("fake/main", ["off reply"])
      base_provider = M113Provider.new("fake/main", ["base reply"])
      off_config = M113Acc.email_config(
        gateway_memory: ["    inject:", "      enabled: false"],
        include_writer: false)
      base_config = M113Acc.email_config(include_writer: false)
      begin
        M113Acc.with_gateway(off_config, off_dir, {"fake/main" => off_provider}, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e5-off", "alice@example.com", "same input")
        end
        M113Acc.with_gateway(base_config, base_dir, {"fake/main" => base_provider}, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e5-base", "alice@example.com", "same input")
        end
        off_system = off_provider.calls.first.first.content
        base_system = base_provider.calls.first.first.content
        off_system.should eq(base_system)
        off_system.should_not contain("## SOUL")
        off_system.should_not contain("## MEMORY")
        off_system.should_not contain("## USER")
        off_system.should_not contain("soul-off")
        off_system.should contain("- triage: 邮件分诊")
        off_system.should contain("You can call tools")
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(off_dir)
        FileUtils.rm_rf(base_dir)
      end
    end

    it "E7 fork 快照：system_prompt 含 SOUL/MEMORY/USER 三层注入" do
      home = M113Acc.tmp_dir("e7-home")
      dir = M113Acc.tmp_dir("e7-gateway")
      M113Acc.write_memory(dir, "main", soul: "soul-fork-e7", memory: "memory-fork-e7",
        user: "user-fork-e7")
      provider = M113Provider.new("fake/main", ["member done"])
      config = M113Acc.email_config(include_writer: false)
      begin
        M113Acc.with_gateway(config, dir, {"fake/main" => provider}, home) do |gateway, _smtp|
          payload = JSON.parse({
            "task"           => "fork with memory",
            "count"          => 1,
            "mode"           => "allSettled",
            "parent_session" => "agent:main:internal:main:fork-m113-e7",
          }.to_json)
          gateway.handle_fork_command(payload)
          wait_for(15.seconds) { provider.calls.size >= 1 }.should be_true
          content = provider.calls.first.first.content
          content.index!("## SOUL").should be < content.index!("## MEMORY")
          content.index!("## MEMORY").should be < content.index!("## USER")
          content.should contain("soul-fork-e7")
          content.should contain("memory-fork-e7")
          content.should contain("user-fork-e7")
        end
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end

    it "E8 HISTORY：turn 收尾追加、截断与上限轮转；追加失败不影响回复" do
      hist_dir = M113Acc.tmp_dir("e8-history")
      begin
        settings = ::Sebas::Agents::Memory::Settings::HistorySettings.new(2, 6)
        now = Time.utc(2026, 12, 24, 12, 0, 0)
        session = "agent:main:test-acc:email:alice@example.com"
        ::Sebas::Agents::Memory::History.append(
          hist_dir, session, "user text long", "agent reply long", settings, now)
        line = File.read(hist_dir / "HISTORY.md").lines.first
        line.should contain("2026-12-24T12:00:00Z")
        line.should contain("channel=email")
        line.should contain("peer=alice@example.com")
        line.should contain("user=user t")
        line.should contain("agent=agent")
        line.should_not contain("user text long")
        ["two", "three", "four"].each do |text|
          ::Sebas::Agents::Memory::History.append(
            hist_dir, session, text, text, settings, now)
        end
        lines = File.read(hist_dir / "HISTORY.md").lines
        lines.size.should eq(2)
        lines[0].should contain("user=three")
        lines[1].should contain("user=four")
        lines.any?(&.includes?("user=user t")).should be_false
      ensure
        FileUtils.rm_rf(hist_dir)
      end

      home = M113Acc.tmp_dir("e8-home")
      dir = M113Acc.tmp_dir("e8-gateway")
      fail_home = M113Acc.tmp_dir("e8-fail-home")
      fail_dir = M113Acc.tmp_dir("e8-fail-gateway")
      Dir.mkdir_p(fail_dir / "agents" / "main" / "HISTORY.md")
      provider = M113Provider.new("fake/main", ["history reply"])
      fail_provider = M113Provider.new("fake/main", ["reply despite history failure"])
      config = M113Acc.email_config(include_writer: false)
      begin
        M113Acc.with_gateway(config, dir, {"fake/main" => provider}, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e8-1", "alice@example.com", "history input")
          history = dir / "agents" / "main" / "HISTORY.md"
          wait_for(5.seconds) { File.exists?(history) && File.read(history).includes?("history input") }
            .should be_true
          lines = File.read(history).lines
          lines.size.should eq(1)
          lines[0].should contain("channel=email")
          lines[0].should contain("peer=alice@example.com")
          lines[0].should contain("user=history input")
          lines[0].should contain("agent=history reply")
          lines[0].should_not contain("tool")
        end
        M113Acc.with_gateway(config, fail_dir, {"fake/main" => fail_provider}, fail_home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e8-fail", "alice@example.com", "history failure input")
          gateway.store.transcripts("agent:main:test-acc:email:alice@example.com")
            .last.content.should eq("reply despite history failure")
          File.directory?(fail_dir / "agents" / "main" / "HISTORY.md").should be_true
        end
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
        FileUtils.rm_rf(fail_home)
        FileUtils.rm_rf(fail_dir)
      end
    end

    it "E9/E10 笔记落盘索引、删除、回填可重入与双 Agent 归属过滤" do
      root = M113Acc.tmp_dir("e9-e10")
      store = ::Sebas::Platform::Store::Store.new(root / "sebas.db")
      begin
        agents_root = root / "agents"
        main_dir = agents_root / "main" / "memory"
        writer_dir = agents_root / "writer" / "memory"
        Dir.mkdir_p(main_dir)
        Dir.mkdir_p(writer_dir)
        File.write(main_dir / "2026-12-24.md", "alpha main-only secret")
        File.write(writer_dir / "2026-12-24.md", "omega writer-only secret")
        File.write(main_dir / "notes.md", "invalid filename ignored")
        Dir.mkdir_p(main_dir / "nested")
        File.write(main_dir / "nested" / "2026-12-23.md", "nested ignored")

        indexed = ::Sebas::Agents::Memory::Notes.backfill(
          store, agents_root, ["main", "writer"])
        indexed.should eq(2)
        store.memo_get(::Sebas::Agents::Memory::Notes::BACKFILL_MEMO).should_not be_nil
        ::Sebas::Agents::Memory::Notes.backfill(
          store, agents_root, ["main", "writer"]).should eq(0)
        store.search_memory("alpha", kind: "note", owner_agent: "main").size.should eq(1)
        store.search_memory("nested", kind: "note").should be_empty

        tool = ::Sebas::Tools::MemorySearchTool.new
        main_ctx = ::Sebas::Tools::ToolContext.new(
          "agent:main:test-acc:email:alice@example.com", "test-acc", "evt-main", store)
        writer_ctx = ::Sebas::Tools::ToolContext.new(
          "agent:writer:test-acc:email:bob@example.com", "test-acc", "evt-writer", store)
        main_out = tool.run(JSON.parse(%({"query":"secret"})), main_ctx)
        main_out.ok?.should be_true
        main_out.output.should contain("alpha main-only secret")
        main_out.output.should_not contain("omega writer-only secret")
        writer_out = tool.run(JSON.parse(%({"query":"secret"})), writer_ctx)
        writer_out.ok?.should be_true
        writer_out.output.should contain("omega writer-only secret")
        writer_out.output.should_not contain("alpha main-only secret")

        store.index_memory("note", "main_agent:2026-12-24", "underscore secret")
        store.index_memory("note", "mainXagent:2026-12-24", "wildcard secret")
        underscore_ctx = ::Sebas::Tools::ToolContext.new(
          "agent:main_agent:test-acc:email:peer", "test-acc", "evt-u", store)
        underscore_out = tool.run(JSON.parse(%({"query":"secret","kind":"note"})), underscore_ctx)
        underscore_out.output.should contain("underscore secret")
        underscore_out.output.should_not contain("wildcard secret")

        session_kind = tool.run(JSON.parse(%({"query":"secret","kind":"session"})), main_ctx)
        session_kind.ok?.should be_false
        session_kind.code.should eq("invalid_args")
        ::Sebas::Agents::Reception::READ_ONLY_TOOLS.includes?("memory.search").should be_false

        watcher = ::Sebas::Agents::Memory::NotesWatcher.new(
          store, agents_root, ["main", "writer"], 20.milliseconds)
        File.write(main_dir / "2026-12-23.md", "beta second note")
        watcher.poll_once
        store.search_memory("beta", kind: "note", owner_agent: "main").size.should eq(1)
        File.write(main_dir / "2026-12-24.md", "gamma updated note")
        watcher.poll_once
        store.search_memory("alpha", kind: "note", owner_agent: "main").should be_empty
        store.search_memory("gamma", kind: "note", owner_agent: "main").size.should eq(1)
        File.delete(writer_dir / "2026-12-24.md")
        watcher.poll_once
        store.search_memory("omega", kind: "note", owner_agent: "writer").should be_empty
        store.memory_keys("note", "writer:").should be_empty
      ensure
        store.close
        FileUtils.rm_rf(root)
      end
    end

    it "E18 存量配置装载与 memory.window 截尾行为不变" do
      legacy = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: fake/main
        YAML
      legacy.gateway.memory.should be_nil
      legacy.agents["main"].memory.should be_nil
      resolved = ::Sebas::Agents::Memory::Settings.resolve(legacy, "main")
      resolved.inject.enabled.should be_true
      resolved.inject.soul.should eq(4000)
      resolved.consolidate.window.should eq(50)
      resolved.consolidate.idle_after.should eq(30.minutes)
      resolved.history.max_lines.should eq(2000)

      window_cfg = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: fake/main
            memory: { window: 2 }
        YAML
      window_cfg.agents["main"].memory.try(&.window).should eq(2)
      window_cfg.agents["main"].memory.try(&.inject).should be_nil

      home = M113Acc.tmp_dir("e18-home")
      dir = M113Acc.tmp_dir("e18-gateway")
      provider = M113Provider.new("fake/main", ["r1", "r2", "r3"])
      config = M113Acc.email_config(main_memory: ["      window: 2"], include_writer: false)
      begin
        M113Acc.with_gateway(config, dir, {"fake/main" => provider}, home) do |gateway, _smtp|
          M113Acc.turn(gateway, "acc-e18-1", "alice@example.com", "first input")
          M113Acc.turn(gateway, "acc-e18-2", "alice@example.com", "second input")
          M113Acc.turn(gateway, "acc-e18-3", "alice@example.com", "third input")
          provider.calls.size.should eq(3)
          first_call = provider.calls[0]
          first_call.size.should eq(2)
          third_call = provider.calls[2]
          third_call.size.should eq(3)
          third_text = third_call.map(&.content).join("\n")
          third_text.should contain("third input")
          third_text.should contain("r2")
          third_text.should_not contain("first input")
          third_text.should_not contain("second input")
          third_text.should_not contain("r1")
        end
      ensure
        FileUtils.rm_rf(home)
        FileUtils.rm_rf(dir)
      end
    end
  end
end
