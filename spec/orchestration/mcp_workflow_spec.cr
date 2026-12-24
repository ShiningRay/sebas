require "spec"
require "file_utils"
require "json"
require "../../src/orchestration/engine"
require "../../src/orchestration/approvals/approvals"
require "../../src/orchestration/dsl/dsl"
require "../../src/tools/executor"
require "../../src/channels/registry"
require "../../src/orchestration/fork/snapshot_builder"
require "../../src/orchestration/fork/capability"
require "../../src/orchestration/fork/executor"
require "../../src/orchestration/fork/expectations"
require "../../src/orchestration/fork/join_writer"

private class Wp2McpSpyTool < Sebas::Tools::Tool
  getter calls = [] of Tuple(JSON::Any, Sebas::Tools::ToolContext)

  def initialize(name : String, side_effect : Sebas::Tools::SideEffect = Sebas::Tools::SideEffect::NetWrite)
    super(name, "workflow MCP spy", Sebas::Tools::ReplaySemantics::Effectful,
      Sebas::Tools::Risk::High, side_effect)
  end

  def run(args : JSON::Any, ctx : Sebas::Tools::ToolContext) : Sebas::Tools::ToolResult
    @calls << {args, ctx}
    Sebas::Tools::ToolResult.success("spy-ok:#{name}")
  end
end

private def wp2_workflow_yaml(id : String, tool : String, agent : String? = nil) : String
  lines = [
    "id: #{id}",
    "trigger:",
    "  type: webhook",
    "  source: hooks/#{id}",
  ]
  lines << "agent: #{agent}" if agent
  lines << "actions:"
  lines << "  - id: a1"
  lines << "    tool: #{tool.to_json}"
  lines << "    args: {}"
  lines.join("\n")
end

private def wp2_engine_config(main_allow : String, worker_allow : String,
                              other_allow : String = %(["*"])) : String
  <<-YAML
    agents:
      main:
        model: test
        tools:
          allow: #{main_allow}
      worker:
        model: test
        tools:
          allow: #{worker_allow}
      other:
        model: test
        tools:
          allow: #{other_allow}
    YAML
end

module Sebas
  describe "MCP Workflow DSL 与 Engine 授权（M12-WP2 #1017）" do
    it "Validator 接受合法 mcp.<server>.<tool> 与四通用工具语法，非法名拒绝" do
      ["mcp.srv.echo", "mcp.srv.resource.list", "mcp.srv.resource.read",
       "mcp.srv.prompt.list", "mcp.srv.prompt.get"].each do |tool|
        wf = Orchestration::DSL::Parser.parse_workflow(wp2_workflow_yaml("wf-syntax", tool))
        errors = Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
        errors.should be_empty
      end
      ["mcp..x", "mcp.srv.", "mcp.srv.bad tool", "mcp.srv.bad`tool", "mpc.srv.echo"].each do |tool|
        wf = Orchestration::DSL::Parser.parse_workflow(wp2_workflow_yaml("wf-bad", tool))
        errors = Orchestration::DSL::Validator.validate(wf, ["main"], ->(_c : String) { [] of String })
        errors.any?(&.includes?("unknown tool")).should be_true
      end
    end

    it "E5 workflow 未精确 allow 的 MCP 工具权限拒绝，不调用 provider/远端" do
      store = Platform::Store::Store.new(Path[Dir.tempdir, "sebas-wp2-wf-deny-#{Random::Secure.hex(4)}", "sebas.db"])
      begin
        worker_allow = %(["*"])
        config = Platform::Config::Config.from_yaml(
          wp2_engine_config(%(["*"]), worker_allow))
        spy = Wp2McpSpyTool.new("mcp.srv.echo")
        registry = Tools::Registry.new
        registry.register(spy)
        engine = Orchestration::Engine.new(store, Tools::Executor.new(registry, Channels::Registry.new))
        engine.approvals = Orchestration::Approvals::Center.new(store)
        engine.config_provider = -> { config }
        provider_agents = [] of String
        engine.mcp_executor_provider = ->(agent_id : String) do
          provider_agents << agent_id
          Tools::Executor.new(registry, Channels::Registry.new)
        end

        wf = Orchestration::DSL::Parser.parse_workflow(wp2_workflow_yaml("wf-deny-main", "mcp.srv.echo"))
        engine.register(wf)
        result = engine.run_sync(wf, "evt-deny-main")
        result.ok?.should be_false
        result.code.should eq("permission_denied")
        provider_agents.should be_empty
        spy.calls.size.should eq(0)

        wf_worker = Orchestration::DSL::Parser.parse_workflow(
          wp2_workflow_yaml("wf-deny-worker", "mcp.srv.echo", "worker"))
        engine.register(wf_worker)
        result_worker = engine.run_sync(wf_worker, "evt-deny-worker")
        result_worker.ok?.should be_false
        result_worker.code.should eq("permission_denied")
        provider_agents.should be_empty
        spy.calls.size.should eq(0)
      ensure
        store.close
      end
    end

    it "E5/E11 workflow 精确 allow 时按 workflow.agent 取投影 Executor，ctx 带 ledger/approvals/独立 request_id" do
      store = Platform::Store::Store.new(Path[Dir.tempdir, "sebas-wp2-wf-allow-#{Random::Secure.hex(4)}", "sebas.db"])
      begin
        config = Platform::Config::Config.from_yaml(
          wp2_engine_config(%(["*", "mcp.srv.echo"]), %(["mcp.srv.echo"])))
        spy = Wp2McpSpyTool.new("mcp.srv.echo")
        registry = Tools::Registry.new
        registry.register(spy)
        engine = Orchestration::Engine.new(store, Tools::Executor.new(registry, Channels::Registry.new))
        approvals = Orchestration::Approvals::Center.new(store)
        engine.approvals = approvals
        engine.config_provider = -> { config }
        provider_agents = [] of String
        engine.mcp_executor_provider = ->(agent_id : String) do
          provider_agents << agent_id
          Tools::Executor.new(registry, Channels::Registry.new)
        end

        wf = Orchestration::DSL::Parser.parse_workflow(wp2_workflow_yaml("wf-allow-main", "mcp.srv.echo"))
        engine.register(wf)
        result = engine.run_sync(wf, "evt-allow-main")
        result.ok?.should be_true
        provider_agents.should eq(["main"])
        spy.calls.size.should eq(1)
        _, ctx = spy.calls.first
        ctx.account_id.should eq("main")
        ctx.session_key.should eq("agent:main:engine:orchestration")
        ctx.event_id.should eq("run:wf-allow-main:evt-allow-main:a1")
        ctx.ledger.should_not be_nil
        ctx.approvals.should eq(approvals)
        ctx.unattended.should be_true
        effects = store.task_payload("run:wf-allow-main:evt-allow-main") || ""
        effects.should contain("mcp.srv.echo")

        wf_worker = Orchestration::DSL::Parser.parse_workflow(
          wp2_workflow_yaml("wf-allow-worker", "mcp.srv.echo", "worker"))
        engine.register(wf_worker)
        result_worker = engine.run_sync(wf_worker, "evt-allow-worker")
        result_worker.ok?.should be_true
        provider_agents.should eq(["main", "worker"])
        spy.calls.size.should eq(2)
        _, worker_ctx = spy.calls.last
        worker_ctx.account_id.should eq("worker")
        worker_ctx.session_key.should eq("agent:worker:engine:orchestration")
        worker_ctx.event_id.should eq("run:wf-allow-worker:evt-allow-worker:a1")

        wf_ghost = Orchestration::DSL::Parser.parse_workflow(
          wp2_workflow_yaml("wf-ghost", "mcp.srv.echo", "ghost"))
        engine.register(wf_ghost)
        ghost_result = engine.run_sync(wf_ghost, "evt-ghost")
        ghost_result.ok?.should be_false
        ghost_result.code.should eq("permission_denied")
        provider_agents.should eq(["main", "worker"])
        spy.calls.size.should eq(2)
      ensure
        store.close
      end
    end

    it "E11 workflow L3 未审批拒绝（有效 Approvals 装配）且不执行副作用" do
      store = Platform::Store::Store.new(Path[Dir.tempdir, "sebas-wp2-wf-l3-#{Random::Secure.hex(4)}", "sebas.db"])
      begin
        config = Platform::Config::Config.from_yaml(
          wp2_engine_config(%(["*", "mcp.srv.deploy"]), %(["*"])))
        spy = Wp2McpSpyTool.new("mcp.srv.deploy", Tools::SideEffect::Irreversible)
        registry = Tools::Registry.new
        registry.register(spy)
        engine = Orchestration::Engine.new(store, Tools::Executor.new(registry, Channels::Registry.new))
        engine.approvals = Orchestration::Approvals::Center.new(store)
        engine.config_provider = -> { config }
        engine.mcp_executor_provider = ->(_agent_id : String) do
          Tools::Executor.new(registry, Channels::Registry.new)
        end
        wf = Orchestration::DSL::Parser.parse_workflow(wp2_workflow_yaml("wf-l3", "mcp.srv.deploy"))
        engine.register(wf)
        result = engine.run_sync(wf, "evt-l3")
        result.ok?.should be_false
        result.code.should eq("approval_denied")
        spy.calls.size.should eq(0)
      ensure
        store.close
      end
    end
  end
end
