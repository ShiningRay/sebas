require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/engine"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/platform/store/store"

# 会话观测工具：把执行上下文的 session_key 回传（M9.6-WP2 派生口径）。
class SessionProbeTool < ::Sebas::Tools::Tool
  getter sessions = Channel(String).new(16)

  def initialize
    super("probe.session", "records ctx session", ::Sebas::Tools::ReplaySemantics::Safe, ::Sebas::Tools::Risk::Low)
  end

  def run(args : JSON::Any, ctx : ::Sebas::Tools::ToolContext) : ::Sebas::Tools::ToolResult
    @sessions.send(ctx.session_key)
    ::Sebas::Tools::ToolResult.success("probed")
  end
end

def ctx_session_tmp_store
  dir = Path[Dir.tempdir, "sebas-engine-ctx-spec", Random::Secure.hex(4)]
  FileUtils.rm_rf(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def ctx_session_workflow(id : String, agent : String?) : ::Sebas::Orchestration::DSL::Workflow
  actions = [
    ::Sebas::Orchestration::DSL::Action.new("a0", "probe.session", %({}), "", "", "", 300),
  ]
  ::Sebas::Orchestration::DSL::Workflow.new(id, "test", true,
    ::Sebas::Orchestration::DSL::Trigger.new("webhook", "", "hooks/#{id}"), actions, nil, agent)
end

module Sebas
  describe "engine ctx_session derivation (M9.6-WP2 #737)" do
    it "derives the main-account session when no agent is configured" do
      store = ctx_session_tmp_store
      tool = SessionProbeTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = ctx_session_workflow("wf-default", nil)
      engine.register(wf)

      engine.run_sync(wf, "evt-default-1").ok?.should be_true
      tool.sessions.receive.should eq("agent:main:engine:orchestration")

      engine.ctx_session_for(wf).should eq("agent:main:engine:orchestration")
    end

    it "derives the configured agent session" do
      store = ctx_session_tmp_store
      tool = SessionProbeTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = ctx_session_workflow("wf-scribe", "scribe")
      engine.register(wf)

      engine.ctx_session_for(wf).should eq("agent:scribe:engine:orchestration")
      engine.run_sync(wf, "evt-scribe-1").ok?.should be_true
      tool.sessions.receive.should eq("agent:scribe:engine:orchestration")
    end

    it "lets an explicit ctx_session override the configured agent" do
      store = ctx_session_tmp_store
      tool = SessionProbeTool.new
      registry = ::Sebas::Tools::Registry.new
      registry.register(tool)
      engine = ::Sebas::Orchestration::Engine.new(store, ::Sebas::Tools::Executor.new(registry, ::Sebas::Channels::Registry.new))
      wf = ctx_session_workflow("wf-explicit", "scribe")
      engine.register(wf)

      engine.run_sync(wf, "evt-explicit-1", ctx_session: "agent:main:engine:custom").ok?.should be_true
      tool.sessions.receive.should eq("agent:main:engine:custom")
    end
  end
end
