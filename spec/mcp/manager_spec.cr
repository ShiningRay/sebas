require "spec"
require "file_utils"
require "../../src/mcp/client/runtime_snapshot"
require "../../src/mcp/bridge/resource_tools"
require "../../src/mcp/bridge/prompt_tools"
require "../../src/platform/process_registry"
require "./support/wp2_helpers"

module Sebas
  describe "MCP Client Manager（M12-WP2 #1017）" do
    it "E3 stdio 全链：发现、显式投影调用、结果与调用记录、停止回收" do
      registry = Platform::ProcessRegistry.new
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.process_registry = registry
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        status = manager.server_status("srv") || raise "missing status"
        status.state.should eq(Mcp::Client::ServerState::Ready)
        status.tool_count.should eq(1)
        status.protocol_version.should eq("2026-07-28")
        manager.remote_tools("srv").map(&.tool.name).should eq(["echo"])
        manager.remote_tools("srv").first.annotations.read_only_hint.should be_true
        registry.list.size.should eq(1)

        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-e3", Random::Secure.hex(4)])
        tools = manager.projected_tools(Set{"web.fetch"})
        names = tools.map(&.name)
        names.should contain("mcp.srv.echo")
        names.should contain("mcp.srv.resource.list")
        names.should contain("mcp.srv.resource.read")
        names.should contain("mcp.srv.prompt.list")
        names.should contain("mcp.srv.prompt.get")
        echo = tools.find(&.name.==("mcp.srv.echo")) || raise "missing echo tool"
        echo.replay.should eq(Tools::ReplaySemantics::Effectful)
        echo.risk.should eq(Tools::Risk::High)
        echo.side_effect.should eq(Tools::SideEffect::NetWrite)
        result = echo.run(Wp2Helpers.args, ctx)
        result.ok?.should be_true
        result.output.should eq("pong:echo")

        records = manager.recent_calls(5)
        records.size.should eq(1)
        record = records.first
        record.status.should eq("completed")
        record.server_id.should eq("srv")
        record.tool.should eq("echo")
        record.generation.should eq(1_i64)
        record.summary_json.should contain("digest")
        record.summary_json.should_not contain("pong")
        manager.call_record(record.request_id).should_not be_nil
      ensure
        manager.stop
        store.try(&.close)
      end
      registry.list.should be_empty
      registry.finished_list.map(&.reason).should contain("terminated")
    end

    it "E7 分页 cursor 拉全目录并传播 ttlMs/cacheScope；annotations 不降级策略" do
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["catalog"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["alpha", "beta"])
        manager.catalog_ttl_ms("srv").should eq(150_i64)
        manager.catalog_cache_scope("srv").should eq("scope-a")
        manager.remote_tools("srv").map(&.tool.name).should eq(["alpha", "beta"])
      ensure
        manager.stop
      end
    end

    it "E6 发现非法/重复条目逐条隐藏并记录有界发现错误，后续合法条目继续" do
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["dirty"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["good", "after"])
        errors = manager.discovery_errors("srv")
        errors.size.should be > 0
        errors.size.should be <= Mcp::Client::ServerRuntime::MAX_DISCOVERY_ERRORS
        joined = errors.join("\n")
        joined.should contain("duplicate tool name")
        joined.should contain("duplicate resource URI")
        joined.should contain("duplicate resource template")
        joined.should contain("duplicate prompt name")
        joined.should contain("bad`name")

        reserved_tools = manager.projected_tools(Set{"mcp.srv.good"})
        reserved_tools.map(&.name).should contain("mcp.srv.after")
        reserved_tools.map(&.name).should_not contain("mcp.srv.good")
        manager.discovery_errors("srv").join("\n").should contain("tool name conflict: mcp.srv.good")
      ensure
        manager.stop
      end
    end

    it "E7 分页、ttlMs/cacheScope 与 TTL 到期重新发现，旧目录不复活" do
      marker = Path[Dir.tempdir, "sebas-wp2-ttl-#{Random::Secure.hex(4)}"]
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["ttl", marker.to_s]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.0.seconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["v1"])
        manager.catalog_ttl_ms("srv").should eq(120_i64)
        manager.catalog_cache_scope("srv").should eq("ttl-scope")
        Wp2Helpers.wait_until(2.seconds) do
          manager.remote_tools("srv").map(&.tool.name) == ["v2"]
        end.should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["v2"])
        manager.discovery_errors("srv").should_not contain("v1")
      ensure
        manager.stop
        File.delete(marker) if File.exists?(marker)
      end
    end

    it "E7 list_changed 后目录与四个通用 resource/prompt 工具读取新 Catalog" do
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["list_changed"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["before_change", "trigger_change"])
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-listchanged", Random::Secure.hex(4)])
        tools = manager.projected_tools
        trigger = tools.find(&.name.==("mcp.srv.trigger_change")) || raise "missing trigger"
        trigger.run(Wp2Helpers.args, ctx).ok?.should be_true
        Wp2Helpers.wait_until(2.seconds) do
          manager.remote_tools("srv").map(&.tool.name) == ["after_change"]
        end.should be_true
        manager.remote_tools("srv").map(&.tool.name).should eq(["after_change"])

        tools2 = manager.projected_tools
        resource_list = tools2.find(&.name.==("mcp.srv.resource.list")) || raise "missing resource.list"
        listed = resource_list.run(Wp2Helpers.args, ctx)
        listed.ok?.should be_true
        listed.output.should contain("file:///new.txt")
        listed.output.should_not contain("file:///old.txt")

        resource_read = tools2.find(&.name.==("mcp.srv.resource.read")) || raise "missing resource.read"
        read_new = resource_read.run(Wp2Helpers.args(%({"uri":"file:///new.txt"})), ctx)
        read_new.ok?.should be_true
        read_new.output.should contain("content:file:///new.txt")
        read_old = resource_read.run(Wp2Helpers.args(%({"uri":"file:///old.txt"})), ctx)
        read_old.ok?.should be_false

        prompt_get = tools2.find(&.name.==("mcp.srv.prompt.get")) || raise "missing prompt.get"
        prompt = prompt_get.run(Wp2Helpers.args(%({"name":"new_prompt"})), ctx)
        prompt.ok?.should be_true
        prompt.output.should contain("prompt:new_prompt")
      ensure
        manager.stop
        store.try(&.close)
      end
    end

    it "E7 单 server 失败降级不阻塞另一 server；重连后重新 discover，旧目录不复活" do
      marker = Path[Dir.tempdir, "sebas-wp2-reconnect-#{Random::Secure.hex(4)}"]
      yaml = <<-YAML
        servers:
          bad:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.wp2.to_json}
            args: ["reconnect", #{marker.to_s.to_json}]
            timeout_ms: 3000
            idle_timeout_ms: 0
          ok:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.wp2.to_json}
            args: ["basic"]
            timeout_ms: 3000
            idle_timeout_ms: 0
        YAML
      config = Wp2Helpers.mcp_config(yaml)
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      options.reconnect_base = 50.milliseconds
      options.reconnect_max = 200.milliseconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.server_status("bad").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        manager.server_status("ok").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        manager.remote_tools("bad").map(&.tool.name).should eq(["before"])
        manager.remote_tools("ok").map(&.tool.name).should eq(["echo"])

        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-reconnect-ctx", Random::Secure.hex(4)])
        bad_tool = manager.projected_tools.find(&.name.==("mcp.bad.before")) || raise "missing bad tool"
        failed = bad_tool.run(Wp2Helpers.args, ctx)
        failed.ok?.should be_false

        Wp2Helpers.wait_until(5.seconds) do
          manager.remote_tools("bad").map(&.tool.name) == ["recovered"]
        end.should be_true
        manager.remote_tools("bad").map(&.tool.name).should eq(["recovered"])
        manager.remote_tools("ok").map(&.tool.name).should eq(["echo"])
        recovered = manager.projected_tools.find(&.name.==("mcp.bad.recovered")) || raise "missing recovered"
        recovered.run(Wp2Helpers.args, ctx).ok?.should be_true
      ensure
        manager.stop
        store.try(&.close)
        File.delete(marker) if File.exists?(marker)
      end
    end

    it "调用记录有界 1000 条，旧 id not_found，摘要不含正文" do
      config = Wp2Helpers.mcp_config(Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(config, 7_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.0.seconds).should be_true
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-records", Random::Secure.hex(4)])
        manager.projected_tools.find(&.name.==("mcp.srv.echo")).should_not be_nil
        1005.times { |i| manager.call_tool("srv", "echo", Wp2Helpers.args, ctx, "call-#{i}") }
        manager.call_records.size.should eq(1000)
        manager.call_record("call-0").should be_nil
        manager.call_record("call-4").should be_nil
        record = manager.call_record("call-5") || raise "missing call-5"
        record.generation.should eq(7_i64)
        record.summary_json.should_not contain("pong")
        record.summary_json.should contain("bytes")
        record.summary_json.should contain("truncated")
      ensure
        manager.stop
        store.try(&.close)
      end
    end

    it "并发预算超限立即 busy，不排队；停止后拒绝新调用并回收进程" do
      yaml = <<-YAML
        servers:
          slow:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.wp2.to_json}
            args: ["slow", "", "5"]
            timeout_ms: 10000
            idle_timeout_ms: 0
            max_concurrent_calls: 1
        YAML
      registry = Platform::ProcessRegistry.new
      options = Mcp::Client::Manager::Options.new
      options.process_registry = registry
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-busy", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.slow.echo")) || raise "missing slow echo"
        first_result : Tools::ToolResult? = nil
        spawn do
          first_result = tool.run(Wp2Helpers.args, ctx)
        end
        Wp2Helpers.wait_until(2.seconds) { manager.active_calls == 1 }.should be_true
        second = tool.run(Wp2Helpers.args, ctx)
        second.ok?.should be_false
        second.code.should eq("mcp_busy")
        second.category.should eq(Tools::ErrorCategory::Transient)
        manager.stop
        Wp2Helpers.wait_until(3.seconds) { !first_result.nil? }.should be_true
        first_result.try(&.ok?).should be_false
        expect_raises(Mcp::Client::CallUnavailableError) do
          manager.call_tool("slow", "echo", Wp2Helpers.args, ctx)
        end
      ensure
        manager.stop
        store.try(&.close)
      end
      registry.list.should be_empty
    end

    it "E9 启动/握手失败回收候选 transport 进程，不遗留孤儿" do
      marker = Path[Dir.tempdir, "sebas-wp2-badhandshake-#{Random::Secure.hex(4)}"]
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["bad_handshake", marker.to_s]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      options.reconnect_base = 200.milliseconds
      options.reconnect_max = 500.milliseconds
      manager = Mcp::Client::Manager.new(config, 1_i64, options)
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.server_status("srv").try(&.state).should eq(Mcp::Client::ServerState::Degraded)
        Wp2Helpers.wait_until(2.seconds) { File.exists?(marker) }.should be_true
        manager.stop
        pid = File.read(marker).strip.to_i
        pid.should be > 0
        Wp2Helpers.wait_until(3.seconds) { !Process.exists?(pid) }.should be_true
      ensure
        manager.stop
        File.delete(marker) if File.exists?(marker)
      end
    end

    it "E11 调用超时区分 timeout（不误判进程退出），记录与结果稳定 code/category" do
      yaml = <<-YAML
        servers:
          srv:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.wp2.to_json}
            args: ["slow", "", "5"]
            timeout_ms: 150
            idle_timeout_ms: 0
        YAML
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        manager.server_status("srv").try(&.state).should eq(Mcp::Client::ServerState::Ready)
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-timeout", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.srv.echo")) || raise "missing echo"
        result = tool.run(Wp2Helpers.args, ctx)
        result.ok?.should be_false
        result.code.should eq("mcp_timeout")
        result.category.should eq(Tools::ErrorCategory::Transient)
        record = manager.recent_calls(1).first
        record.status.should eq("timeout")
        record.error_code.should eq("timeout")
        record.category.should eq("timeout")
        manager.server_status("srv").try(&.state).should eq(Mcp::Client::ServerState::Ready)
      ensure
        manager.stop
        store.try(&.close)
      end
    end

    it "E9 停止回收 stdio 派生的孙进程（进程树）" do
      yaml = <<-YAML
        servers:
          srv:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.legacy.to_json}
            args: ["grandchild"]
            timeout_ms: 5000
            idle_timeout_ms: 0
        YAML
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      manager = Mcp::Client::Manager.new(Wp2Helpers.mcp_config(yaml), 1_i64, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      grandchild = 0
      begin
        manager.start
        manager.wait_until_settled(3.seconds).should be_true
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-grandchild", Random::Secure.hex(4)])
        tool = manager.projected_tools.find(&.name.==("mcp.srv.echo")) || raise "missing echo"
        result = tool.run(Wp2Helpers.args, ctx)
        result.ok?.should be_true
        grandchild = result.output.strip.to_i
        grandchild.should be > 0
        Process.exists?(grandchild).should be_true
        manager.stop
        Wp2Helpers.wait_until(5.seconds) { !Process.exists?(grandchild) }.should be_true
      ensure
        manager.stop
        store.try(&.close)
      end
    end
  end
end
