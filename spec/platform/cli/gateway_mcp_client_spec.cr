require "spec"
require "file_utils"
require "json"
require "../../../src/platform/cli/gateway"
require "../../../src/platform/config/loader"
require "../../support/gateway_spec_helper"
require "../../mcp/support/wp2_helpers"

private def wp2_gateway_server_yaml(id : String, args : Array(String), timeout_ms : Int64 = 10_000_i64) : String
  rendered_args = args.map(&.to_json).join(", ")
  [
    "    #{id}:",
    "      transport: stdio",
    "      command: #{Wp2Helpers::FakeBin.wp2.to_json}",
    "      args: [#{rendered_args}]",
    "      timeout_ms: #{timeout_ms}",
    "      idle_timeout_ms: 300000",
    "      max_concurrent_calls: 2",
  ].join("\n")
end

private def wp2_gateway_yaml(servers_yaml : String, main_allow : Array(String), worker_allow : Array(String)) : String
  main_json = main_allow.map(&.to_json).join(", ")
  worker_json = worker_allow.map(&.to_json).join(", ")
  lines = [
    "gateway:",
    "  http: { port: 0 }",
    "  ipc: { port: 0 }",
    "agents:",
    "  main:",
    "    model: fake/chat",
    "    tools:",
    "      allow: [#{main_json}]",
    "  worker:",
    "    model: fake/chat",
    "    tools:",
    "      allow: [#{worker_json}]",
  ]
  unless servers_yaml.strip.empty?
    lines << "mcp:"
    lines << "  servers:"
    lines << servers_yaml
  end
  lines.join("\n")
end

private def wp2_gateway_workflow(id : String, tool : String, agent : String? = nil) : ::Sebas::Orchestration::DSL::Workflow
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
  ::Sebas::Orchestration::DSL::Parser.parse_workflow(lines.join("\n"))
end

module Sebas
  describe "Gateway MCP Client 装配与 generation 热更新（M12-WP2 #1017）" do
    it "E3/E5 Gateway agent_turn 经 Face/Executor 调用精确 allow 的 MCP 工具" do
      server_yaml = wp2_gateway_server_yaml("srv", ["basic"])
      yaml = wp2_gateway_yaml(server_yaml, ["*", "mcp.srv.echo"], ["mcp.srv.echo"]) +
             "\nchannels:\n  email:\n    accounts:\n      - id: acc1\n        platform: 127.0.0.1\n        receive: imap-idle\n        smtp: { port: 2525, tls: none }\n        credentials: { user: me@example.com, password: p }\n" +
             "\nbindings:\n  - { channel: email, account: acc1, peer: \"*\", agent: main }\n"
      dir = gateway_tmp_dir("wp2-mcp-agent-turn")
      previous = Platform::Config::CURRENT.get
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      config = Platform::Config::Loader.from_content(yaml)
      tool_call = "```json\n{\"tool\": \"mcp.srv.echo\", \"args\": {}}\n```"
      gateway = Platform::CLI::Gateway.new(config, dir, mcp_manager_options: options) do |agent, _key|
        provider = Providers::FakeProvider.new(agent.model, [] of String)
        provider.stream_script = [[tool_call], ["final answer"]] of Array(String)
        provider.as(Providers::Provider)
      end
      begin
        runtime = gateway.mcp_runtime
        runtime.server_status("srv").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        gateway.process_message(Platform::Bus::InboundMessage.new(
          "evt-gw-mcp-turn", "email", "acc1", "peer@example.com", "call mcp"))
        calls = runtime.recent_calls(5)
        calls.size.should eq(1)
        calls.first.tool.should eq("echo")
        calls.first.server_id.should eq("srv")
        calls.first.status.should eq("completed")
        calls.first.generation.should eq(1_i64)
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous) if previous
        FileUtils.rm_rf(dir)
      end
    end

    it "E5 Gateway 装配：默认 main allow=* 拒绝 MCP；worker 精确 allow 经 Face 调远端" do
      server_yaml = wp2_gateway_server_yaml("srv", ["basic"])
      yaml = wp2_gateway_yaml(server_yaml, ["*"], ["mcp.srv.echo"])
      dir = gateway_tmp_dir("wp2-mcp-gateway")
      registry = Platform::ProcessRegistry.new
      previous = Platform::Config::CURRENT.get
      options = Mcp::Client::Manager::Options.new
      options.process_registry = registry
      options.initial_wait = 3.seconds
      config = Platform::Config::Loader.from_content(yaml)
      gateway = Platform::CLI::Gateway.new(config, dir, mcp_manager_options: options) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"]).as(Providers::Provider)
      end
      begin
        runtime = gateway.mcp_runtime
        runtime.generation.should eq(1_i64)
        runtime.server_status("srv").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        runtime.projected_tools.map(&.name).should contain("mcp.srv.echo")

        wf_main = wp2_gateway_workflow("wf-gw-deny", "mcp.srv.echo")
        gateway.engine.register(wf_main)
        denied = gateway.engine.run_sync(wf_main, "evt-gw-deny")
        denied.ok?.should be_false
        denied.code.should eq("permission_denied")
        runtime.recent_calls(10).should be_empty

        wf_worker = wp2_gateway_workflow("wf-gw-allow", "mcp.srv.echo", "worker")
        gateway.engine.register(wf_worker)
        allowed = gateway.engine.run_sync(wf_worker, "evt-gw-allow")
        allowed.ok?.should be_true
        calls = runtime.recent_calls(10)
        calls.size.should eq(1)
        calls.first.status.should eq("completed")
        calls.first.generation.should eq(1_i64)
        calls.first.server_id.should eq("srv")
        calls.first.tool.should eq("echo")
        registry.list.size.should eq(1)
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous) if previous
        FileUtils.rm_rf(dir)
      end
      registry.list.should be_empty
    end

    it "E8 热更新：删除/新增切 generation；旧在途调用保持旧身份；无效配置回滚保留旧快照" do
      slow_yaml = wp2_gateway_server_yaml("s1", ["slow", "", "1"], 15_000_i64)
      initial = wp2_gateway_yaml(slow_yaml, ["*", "mcp.s1.echo"], ["mcp.s2.echo"])
      dir = gateway_tmp_dir("wp2-mcp-reload")
      config_path = dir / "config.yaml"
      File.write(config_path, initial)
      previous = Platform::Config::CURRENT.get
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      options.drain_timeout = 3.seconds
      config = Platform::Config::Loader.from_content(initial)
      gateway = Platform::CLI::Gateway.new(config, dir, config_path.to_s,
        mcp_manager_options: options) do |agent, _key|
        Providers::FakeProvider.new(agent.model, ["ok"]).as(Providers::Provider)
      end
      begin
        old_runtime = gateway.mcp_runtime
        old_runtime.generation.should eq(1_i64)
        old_runtime.server_status("s1").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        old_tools = old_runtime.projected_tools
        old_tools.map(&.name).should contain("mcp.s1.echo")

        wf_old = wp2_gateway_workflow("wf-gw-old", "mcp.s1.echo")
        gateway.engine.register(wf_old)
        old_done = Channel(Tools::ToolResult).new(1)
        spawn do
          result = gateway.engine.run_sync(wf_old, "evt-gw-old")
          old_done.send(result)
        end
        Wp2Helpers.wait_until(3.seconds) { old_runtime.active_calls == 1 }.should be_true

        deleted = wp2_gateway_yaml("", ["*", "mcp.s1.echo"], ["mcp.s2.echo"])
        File.write(config_path, deleted)
        reload_done = Channel(Hash(String, JSON::Any)).new(1)
        spawn do
          reload_done.send(gateway.trigger_reload)
        end
        old_result = old_done.receive
        old_result.ok?.should be_true
        reload = reload_done.receive
        reload["accepted"].as_bool.should be_true

        old_runtime.sealed?.should be_true
        old_runtime.manager.stopped?.should be_true
        old_records = old_runtime.call_records
        old_records.size.should eq(1)
        old_records.first.generation.should eq(1_i64)
        old_records.first.status.should eq("completed")
        old_runtime.projected_tools.find(&.name.==("mcp.s1.echo")).should be_nil

        new_runtime = gateway.mcp_runtime
        new_runtime.generation.should eq(2_i64)
        new_runtime.statuses.should be_empty
        new_runtime.projected_tools.should be_empty

        added_yaml = wp2_gateway_server_yaml("s2", ["basic"])
        added = wp2_gateway_yaml(added_yaml, ["*", "mcp.s1.echo"], ["mcp.s2.echo"])
        File.write(config_path, added)
        reload2 = gateway.trigger_reload
        reload2["accepted"].as_bool.should be_true
        runtime3 = gateway.mcp_runtime
        runtime3.generation.should eq(3_i64)
        runtime3.server_status("s2").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        runtime3.server_status("s1").should be_nil
        runtime3.projected_tools.map(&.name).should contain("mcp.s2.echo")

        wf_new = wp2_gateway_workflow("wf-gw-new", "mcp.s2.echo", "worker")
        gateway.engine.register(wf_new)
        result_new = gateway.engine.run_sync(wf_new, "evt-gw-new")
        result_new.ok?.should be_true
        new_calls = runtime3.recent_calls(10)
        new_calls.size.should eq(1)
        new_calls.first.generation.should eq(3_i64)
        new_calls.first.server_id.should eq("s2")

        File.write(config_path, "gateway:\n  http: { port: 0 }\nagents:\n  main:\n    model: fake/chat\nmcp:\n  servers:\n    bad:\n      transport: nope\n      url: ftp://example.com/x\n")
        rejected = gateway.trigger_reload
        rejected["accepted"].as_bool.should be_false
        gateway.mcp_runtime.generation.should eq(3_i64)
        wf_again = wp2_gateway_workflow("wf-gw-again", "mcp.s2.echo", "worker")
        gateway.engine.register(wf_again)
        result_again = gateway.engine.run_sync(wf_again, "evt-gw-again")
        result_again.ok?.should be_true
        gateway.mcp_runtime.call_records.size.should eq(2)
      ensure
        gateway.shutdown
        Platform::Config::CURRENT.set(previous) if previous
        FileUtils.rm_rf(dir)
      end
    end
  end
end
