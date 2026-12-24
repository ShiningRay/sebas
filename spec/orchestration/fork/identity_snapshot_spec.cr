# spec-external-ok: 仅在临时目录读写本地记忆文件与 SQLite，不访问外部服务
require "spec"
require "file_utils"
require "random/secure"
require "../../../src/platform/config/loader"
require "../../../src/platform/config/reload"
require "../../../src/platform/store/store"
require "../../../src/platform/cli/gateway"
require "../../../src/orchestration/fork/executor"
require "../../../src/orchestration/fork/expectations"
require "../../../src/orchestration/fork/snapshot_builder"

class IdentitySnapshotProvider < ::Sebas::Providers::Provider
  getter seen : Array(Array(::Sebas::Providers::Message))

  def initialize(@on_call : Proc(Int32, Nil)? = nil)
    super("fake/identity-snapshot")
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

def id_snapshot_env(name : String) : {Path, ::Sebas::Platform::Store::Store, ::Sebas::Orchestration::Fork::Expectations}
  dir = Path[Dir.tempdir, "sebas-fork-identity-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  store.create_task("parent-1", "fork_parent")
  expectations = ::Sebas::Orchestration::Fork::Expectations.new(store)
  {dir, store, expectations}
end

def id_snapshot_input : ::Sebas::Orchestration::Fork::SnapshotBuilder::Input
  ::Sebas::Orchestration::Fork::SnapshotBuilder::Input.new(
    task: "research", count: 2, window: nil, include: nil,
    tools: nil, role: "researcher", mode: "allSettled", deadline: 3600)
end

module Sebas
  describe "fork 快照身份块（M11.8-WP1 #1215，契约 agent-identity-prompt.md §7 / §10 E8）" do
    it "E8 快照与主 turn 共用 IdentityPrompt.build：父身份 + role note，冻结于快照且 role 不重复进身份字段" do
      dir, store, expectations = id_snapshot_env("frozen")
      agent_dir = dir / "agents" / "main"
      Dir.mkdir_p(agent_dir)
      File.write(agent_dir / "SOUL.md", "soul-parent")
      File.write(agent_dir / "MEMORY.md", "memory-parent")
      File.write(agent_dir / "USER.md", "user-parent")
      parent_session = "agent:main:test-acc:email:alice@example.com"
      store.append_transcript(parent_session, "user", "parent context")

      provider = IdentitySnapshotProvider.new(->(call : Int32) {
        File.write(agent_dir / "SOUL.md", "soul-mutated") if call == 1
        nil
      })
      previous = ::Sebas::Platform::Config::CURRENT.get
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: deepseek/deepseek-chat
            display_name: Parent Agent
        YAML
      ::Sebas::Platform::Config::CURRENT.set(config)
      begin
        executor = ::Sebas::Orchestration::Fork::Executor.new(store, expectations,
          -> { provider.as(::Sebas::Providers::Provider) }, max_concurrent: 1, auto_join_write: false)
        results = executor.run("parent-1", parent_session, "main", "", "", id_snapshot_input)
        results.size.should eq(2)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end

      provider.seen.size.should eq(2)
      provider.seen.each do |messages|
        system = messages.first
        system.role.should eq("system")
        content = system.content
        content.should start_with("## Identity and environment\n\n")
        content.should contain("- Agent: main (Parent Agent)")
        content.should contain("- Product: Sebas #{Sebas.version_string}")
        content.should contain("- Model: deepseek-chat")
        content.should contain("- Provider: deepseek")
        content.should contain("- Platform: #{Agents::IdentityPrompt.platform_name}")
        content.should contain("- Channel: email")
        content.should match(/- Date: \d{4}-\d{2}-\d{2}/)
        content.should contain("Role card: researcher.")
        content.should contain("fork member 1 of 2") if provider.seen.index(messages) == 0
        content.should_not contain("researcher (")
        content.should_not contain("soul-mutated")
        identity_i = content.index!("## Identity and environment")
        soul_i = content.index!("## SOUL")
        memory_i = content.index!("## MEMORY")
        user_i = content.index!("## USER")
        identity_i.should eq(0)
        identity_i.should be < soul_i
        soul_i.should be < memory_i
        memory_i.should be < user_i
        content.should contain("soul-parent")
        content.should contain("memory-parent")
        content.should contain("user-parent")
        content.scan("Role card: researcher.").size.should eq(1)
      end
      store.close
      FileUtils.rm_rf(dir)
    end

    it "E8 关闭 identity 时快照无身份块但仍保留三层记忆与 role note；关闭 memory 时保留身份块" do
      dir, store, expectations = id_snapshot_env("disabled")
      agent_dir = dir / "agents" / "main"
      Dir.mkdir_p(agent_dir)
      File.write(agent_dir / "SOUL.md", "soul-disabled")
      parent_session = "agent:main:test-acc:email:bob@example.com"

      provider = IdentitySnapshotProvider.new
      previous = ::Sebas::Platform::Config::CURRENT.get
      config = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        identity:
          inject: { enabled: false }
        agents:
          main:
            model: deepseek/deepseek-chat
            display_name: Parent Agent
        YAML
      ::Sebas::Platform::Config::CURRENT.set(config)
      begin
        executor = ::Sebas::Orchestration::Fork::Executor.new(store, expectations,
          -> { provider.as(::Sebas::Providers::Provider) }, max_concurrent: 1, auto_join_write: false)
        executor.run("parent-1", parent_session, "main", "", "", id_snapshot_input)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
      provider.seen.each do |messages|
        content = messages.first.content
        content.should_not contain("## Identity and environment")
        content.should contain("## SOUL\n\nsoul-disabled")
        content.should contain("Role card: researcher.")
      end

      provider2 = IdentitySnapshotProvider.new
      config2 = ::Sebas::Platform::Config::Loader.from_content(<<-YAML)
        gateway:
          memory:
            inject: { enabled: false }
        agents:
          main:
            model: deepseek/deepseek-chat
            display_name: Parent Agent
        YAML
      ::Sebas::Platform::Config::CURRENT.set(config2)
      begin
        executor2 = ::Sebas::Orchestration::Fork::Executor.new(store, expectations,
          -> { provider2.as(::Sebas::Providers::Provider) }, max_concurrent: 1, auto_join_write: false)
        executor2.run("parent-1", parent_session, "main", "", "", id_snapshot_input)
      ensure
        ::Sebas::Platform::Config::CURRENT.set(previous)
      end
      provider2.seen.each do |messages|
        content = messages.first.content
        content.should start_with("## Identity and environment")
        content.should_not contain("## SOUL")
        content.should contain("Role card: researcher.")
      end
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
