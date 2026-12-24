# spec-external-ok: 仅在临时目录读写本地记忆文件与 SQLite，不访问任何外部服务
require "spec"
require "file_utils"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/store/store"
require "../../../src/orchestration/fork/executor"
require "../../../src/orchestration/fork/expectations"
require "../../../src/orchestration/fork/snapshot_builder"

class MemorySnapshotProvider < ::Sebas::Providers::Provider
  getter seen : Array(Array(::Sebas::Providers::Message))

  def initialize(@on_call : Proc(Int32, Nil)? = nil)
    super("fake/memory-snapshot")
    @seen = [] of Array(::Sebas::Providers::Message)
    @calls = 0
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen << messages
    @calls += 1
    @on_call.try(&.call(@calls))
    ::Sebas::Providers::Completion.new("member done", nil)
  end
end

def memory_snapshot_env(name : String) : {Path, ::Sebas::Platform::Store::Store, ::Sebas::Orchestration::Fork::Expectations}
  dir = Path[Dir.tempdir, "sebas-fork-memory-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  store.create_task("parent-1", "fork_parent")
  expectations = ::Sebas::Orchestration::Fork::Expectations.new(store)
  {dir, store, expectations}
end

def memory_snapshot_input(include_list : Array(String)? = nil) : ::Sebas::Orchestration::Fork::SnapshotBuilder::Input
  ::Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
    task: "parallel research", count: 2, window: nil, include: include_list,
    tools: nil, role: nil, mode: "allSettled", deadline: 3600
  )
end

module Sebas
  describe "fork 快照三层记忆注入（M11.3-WP2 #957，契约 §6 E7）" do
    it "E7 SnapshotBuilder：include 含 system_prompt 时写入组装输出，不含时整段不出现" do
      input = memory_snapshot_input
      included = ::Sebas::Orchestration::Fork::SnapshotBuilder.build(
        [] of ::Sebas::Platform::Store::TranscriptRow,
        "## SOUL\n\nsoul-prompt\n\n## MEMORY\n\nmemory-prompt", "", input, 1)
      included.first.role.should eq("system")
      included.first.content.should contain("## SOUL\n\nsoul-prompt")
      included.first.content.should contain("## MEMORY\n\nmemory-prompt")

      excluded = ::Sebas::Orchestration::Fork::SnapshotBuilder.build(
        [] of ::Sebas::Platform::Store::TranscriptRow,
        "## SOUL\n\nsoul-prompt", "", input.copy_with(include: %w[transcripts skills]), 1)
      excluded.first.content.should_not contain("## SOUL")
      excluded.first.content.should_not contain("soul-prompt")
      excluded.first.content.should contain("fork member 1 of 2")
    end

    it "E7 Executor：快照带三层注入段并在首成员执行前冻结（成员期间手改文件不影响本轮）" do
      dir, store, expectations = memory_snapshot_env("frozen")
      agent_dir = dir / "agents" / "main"
      Dir.mkdir_p(agent_dir)
      File.write(agent_dir / "SOUL.md", "soul-frozen-content")
      File.write(agent_dir / "MEMORY.md", "memory-old-content")
      File.write(agent_dir / "USER.md", "user-frozen-content")
      parent_session = "agent:main:test-acc:email:alice@example.com"
      store.append_transcript(parent_session, "user", "parent context")

      provider = MemorySnapshotProvider.new(->(call : Int32) {
        # 首成员调用后手改 MEMORY.md：第二成员仍应看到快照冻结时的旧内容。
        File.write(agent_dir / "MEMORY.md", "memory-new-content") if call == 1
        nil
      })
      previous = ::Sebas::Platform::Config::CURRENT.get
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: fake/chat
        YAML
      ::Sebas::Platform::Config::CURRENT.set(config)
      begin
        executor = ::Sebas::Orchestration::Fork::Executor.new(store, expectations,
          -> { provider.as(::Sebas::Providers::Provider) }, max_concurrent: 1, auto_join_write: false)
        results = executor.run("parent-1", parent_session, "main", "", "", memory_snapshot_input)
        results.size.should eq(2)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end

      File.read(agent_dir / "MEMORY.md").should eq("memory-new-content")
      provider.seen.size.should eq(2)
      provider.seen.each do |messages|
        system = messages.first
        system.role.should eq("system")
        content = system.content
        soul_i = content.index!("## SOUL")
        memory_i = content.index!("## MEMORY")
        user_i = content.index!("## USER")
        soul_i.should be < memory_i
        memory_i.should be < user_i
        content.should contain("soul-frozen-content")
        content.should contain("memory-old-content")
        content.should contain("user-frozen-content")
        content.should_not contain("memory-new-content")
      end
      store.close
      FileUtils.rm_rf(dir)
    end

    it "E7 Executor：inject.enabled=false 时快照不带三层注入段" do
      dir, store, expectations = memory_snapshot_env("disabled")
      agent_dir = dir / "agents" / "main"
      Dir.mkdir_p(agent_dir)
      File.write(agent_dir / "SOUL.md", "soul-disabled-content")
      File.write(agent_dir / "MEMORY.md", "memory-disabled-content")
      File.write(agent_dir / "USER.md", "user-disabled-content")
      parent_session = "agent:main:test-acc:email:bob@example.com"

      provider = MemorySnapshotProvider.new
      previous = ::Sebas::Platform::Config::CURRENT.get
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          memory:
            inject: { enabled: false }
        agents:
          main:
            model: fake/chat
        YAML
      ::Sebas::Platform::Config::CURRENT.set(config)
      begin
        executor = ::Sebas::Orchestration::Fork::Executor.new(store, expectations,
          -> { provider.as(::Sebas::Providers::Provider) }, max_concurrent: 1, auto_join_write: false)
        executor.run("parent-1", parent_session, "main", "", "", memory_snapshot_input)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end

      provider.seen.size.should eq(2)
      provider.seen.each do |messages|
        content = messages.first.content
        content.should_not contain("## SOUL")
        content.should_not contain("## MEMORY")
        content.should_not contain("## USER")
        content.should_not contain("soul-disabled-content")
      end
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
