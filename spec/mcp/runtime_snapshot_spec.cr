require "spec"
require "file_utils"
require "json"
require "../../src/mcp/client/runtime_snapshot"
require "./support/wp2_helpers"

module Sebas
  describe "MCP RuntimeSnapshot / generation（M12-WP2 #1017）" do
    it "prepare 启动候选；调用记录带 generation；seal 后不得登记新调用；stop 回收" do
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      snapshot = Mcp::Client::RuntimeSnapshot.prepare(5_i64, config, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      begin
        snapshot.generation.should eq(5_i64)
        snapshot.sealed?.should be_false
        snapshot.statuses.first.state.should eq(Mcp::Client::ServerState::Ready)
        projected = snapshot.projected_tools
        projected.map(&.name).should contain("mcp.srv.echo")
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-snapshot", Random::Secure.hex(4)])
        result = snapshot.call_tool("srv", "echo", Wp2Helpers.args, ctx, "req-1")
        result.render_text.first.should eq("pong:echo")
        resource_list = projected.find(&.name.==("mcp.srv.resource.list")) || raise "missing resource.list"
        resource_list.run(Wp2Helpers.args, ctx).output.should contain("file:///readme.md")
        resource_read = projected.find(&.name.==("mcp.srv.resource.read")) || raise "missing resource.read"
        resource_read.run(Wp2Helpers.args(%({"uri":"file:///readme.md"})), ctx).ok?.should be_true
        record = snapshot.call_record("req-1") || raise "missing record"
        record.generation.should eq(5_i64)
        record.status.should eq("completed")
        record.server_id.should eq("srv")

        snapshot.seal!
        snapshot.sealed?.should be_true
        snapshot.projected_tools.should be_empty
        expect_raises(Mcp::Client::CallUnavailableError) do
          snapshot.read_resource("srv", "file:///readme.md")
        end
        snapshot.begin_call("srv", "echo", ctx, "req-2").should be_nil
        expect_raises(Mcp::Client::CallUnavailableError) do
          snapshot.call_tool("srv", "echo", Wp2Helpers.args, ctx, "req-3")
        end
        snapshot.call_record("req-2").should be_nil
        snapshot.drain!(100.milliseconds).should be_true
      ensure
        snapshot.stop!
        store.try(&.close)
      end
      snapshot.manager.stopped?.should be_true
    end

    it "E9 drain 超时有界返回并停止回收：在途慢调用 active 计数归零、新旧 generation 不混" do
      registry = Platform::ProcessRegistry.new
      config = Wp2Helpers.mcp_config(<<-YAML)
        servers:
          slow:
            transport: stdio
            command: #{Wp2Helpers::FakeBin.wp2.to_json}
            args: ["slow", "", "8"]
            timeout_ms: 15000
            idle_timeout_ms: 0
        YAML
      options = Mcp::Client::Manager::Options.new
      options.process_registry = registry
      options.initial_wait = 3.seconds
      snapshot = Mcp::Client::RuntimeSnapshot.prepare(1_i64, config, options)
      # ameba:disable Lint/UselessAssign -- ensure 中关闭，initial nil 占位
      store : Platform::Store::Store? = nil
      done = Channel(Exception?).new(1)
      begin
        snapshot.statuses.first.state.should eq(Mcp::Client::ServerState::Ready)
        ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-drain", Random::Secure.hex(4)])
        spawn do
          error : Exception? = nil
          begin
            snapshot.call_tool("slow", "echo", Wp2Helpers.args, ctx, "slow-call")
          rescue ex : Exception
            error = ex
          end
          done.send(error)
        end
        Wp2Helpers.wait_until(3.seconds) { snapshot.active_calls == 1 }.should be_true
        registry.list.size.should eq(1)

        snapshot.seal!
        snapshot.begin_call("slow", "echo", ctx, "late").should be_nil
        snapshot.drain!(150.milliseconds).should be_false
        snapshot.stop!
        error = done.receive
        error.should_not be_nil
        Wp2Helpers.wait_until(3.seconds) { snapshot.active_calls == 0 }.should be_true
        record = snapshot.call_record("slow-call") || raise "missing slow record"
        record.status.should eq("outcome_unknown")
        record.generation.should eq(1_i64)
        registry.list.should be_empty
        snapshot.manager.stopped?.should be_true
      ensure
        snapshot.stop!
        store.try(&.close)
      end
    end

    it "未提交候选 rollback 回收 Manager" do
      config = Wp2Helpers.mcp_config(
        Wp2Helpers.stdio_yaml(Wp2Helpers::FakeBin.wp2, ["basic"]))
      options = Mcp::Client::Manager::Options.new
      options.initial_wait = 3.seconds
      candidate = Mcp::Client::RuntimeSnapshot.prepare(2_i64, config, options)
      candidate.committed?.should be_false
      candidate.rollback!
      candidate.manager.stopped?.should be_true
      candidate.committed?.should be_false
      ctx, store = Wp2Helpers.ctx(Path[Dir.tempdir, "sebas-wp2-rollback", Random::Secure.hex(4)])
      begin
        expect_raises(Mcp::Client::CallUnavailableError) do
          candidate.call_tool("srv", "echo", Wp2Helpers.args, ctx, "after-rollback")
        end
      ensure
        store.close
      end
    end
  end
end
