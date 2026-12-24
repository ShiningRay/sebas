require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/channels/registry"
require "../../src/tools/registry"
require "../../src/tools/executor"
require "../../src/mcp/bridge/tool_bridge"
require "../../src/mcp/protocol/types"

def bridge_tool(name : String,
                schema : String = %({"type":"object","properties":{"q":{"type":"string"}},"required":["q"]})) : ::Sebas::Mcp::Protocol::Types::Tool
  ::Sebas::Mcp::Protocol::Types::Tool.parse(
    JSON.parse(%({"name":#{name.to_json},"description":"remote #{name}","inputSchema":#{schema}})))
end

def bridge_ok(text : String) : ::Sebas::Mcp::Protocol::Types::CallToolResult
  ::Sebas::Mcp::Protocol::Types::CallToolResult.new(
    [::Sebas::Mcp::Protocol::Types::ContentBlock.new("text", text: text)])
end

def bridge_ctx(dir : Path) : {::Sebas::Tools::ToolContext, ::Sebas::Platform::Store::Store}
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  {::Sebas::Tools::ToolContext.new("agent:main:s:e:p", "internal", "evt", store), store}
end

module Sebas
  describe "MCP 工具桥接（M8.3-WP6 #467）" do
    caller = ->(name : String, _args : JSON::Any?) { bridge_ok("ok:#{name}") }

    it "命名 mcp.<server>.<tool>，非法标识拒绝" do
      Mcp::Bridge::Naming.qualified("github", "search").should eq("mcp.github.search")
      expect_raises(Mcp::Bridge::NamingError) { Mcp::Bridge::Naming.qualified("bad id", "x") }
      expect_raises(Mcp::Bridge::NamingError) { Mcp::Bridge::Naming.qualified("srv", "bad`tool") }
    end

    it "重名注册逐条隔离：隐藏冲突条目不覆盖、不加后缀，不抛错中断" do
      registry = Tools::Registry.new
      remotes = [Mcp::Bridge::RemoteTool.new(bridge_tool("search"))]
      Mcp::Bridge.register(registry, caller, "github", remotes).should eq(["mcp.github.search"])
      outcomes = [] of Mcp::Bridge::RegistrationOutcome
      Mcp::Bridge.register(registry, caller, "github", remotes, outcomes: outcomes).should eq([] of String)
      outcomes.size.should eq(1)
      outcomes.first.status.should eq("hidden")
      outcomes.first.error_code.should eq("conflict")
      registry.names.should eq(["mcp.github.search"])
    end

    it "默认元数据 Effectful/High/NetWrite，描述标记不可信" do
      tool = Mcp::Bridge::McpTool.new(caller, "srv", bridge_tool("t"), Mcp::Bridge::ToolPolicy.defaults)
      tool.replay.should eq(Tools::ReplaySemantics::Effectful)
      tool.risk.should eq(Tools::Risk::High)
      tool.side_effect.should eq(Tools::SideEffect::NetWrite)
      tool.description.should contain("不可信数据")
    end

    it "远端提示不能降级；只有宿主显式覆盖才可降为 Safe/ReadOnly" do
      hints = Mcp::Bridge::Annotations.new(read_only_hint: true, idempotent_hint: true)
      Mcp::Bridge::ToolPolicy.resolve(hints, Mcp::Bridge::HostOverride.new).side_effect
        .should eq(Tools::SideEffect::NetWrite)
      override = Mcp::Bridge::HostOverride.new(replay: Tools::ReplaySemantics::Safe,
        side_effect: Tools::SideEffect::ReadOnly)
      policy = Mcp::Bridge::ToolPolicy.resolve(hints, override)
      policy.replay.should eq(Tools::ReplaySemantics::Safe)
      policy.side_effect.should eq(Tools::SideEffect::ReadOnly)
    end

    it "destructive 提示把宿主降级顶回 NetWrite" do
      hints = Mcp::Bridge::Annotations.new(destructive_hint: true)
      override = Mcp::Bridge::HostOverride.new(side_effect: Tools::SideEffect::ReadOnly)
      Mcp::Bridge::ToolPolicy.resolve(hints, override).side_effect
        .should eq(Tools::SideEffect::NetWrite)
    end

    it "L3 不可逆工具未批拒绝（Executor 接线）" do
      registry = Tools::Registry.new
      Mcp::Bridge.register(registry, caller, "srv",
        [Mcp::Bridge::RemoteTool.new(bridge_tool("deploy"))],
        Mcp::Bridge::HostOverride.new(side_effect: Tools::SideEffect::Irreversible))
      executor = Tools::Executor.new(registry, Channels::Registry.new)
      ctx, store = bridge_ctx(Path[Dir.tempdir, "sebas-bridge-l3", Random::Secure.hex(4)])
      result = executor.run("mcp.srv.deploy", JSON.parse(%({"q":"x"})), ctx)
      result.ok?.should be_false
      result.error.as(String).should contain("requires an approvals assembly")
      store.close
    end

    it "结果映射：文本 + 结构化 JSON + 非文本摘要 + 截断 + isError" do
      blocks = [
        Mcp::Protocol::Types::ContentBlock.new("text", text: "hello"),
        Mcp::Protocol::Types::ContentBlock.new("image", mime_type: "image/png", bytes: 12_i64),
      ]
      result = Mcp::Protocol::Types::CallToolResult.new(blocks, false, JSON.parse(%({"a":1})))
      mapped = Mcp::Bridge::ResultMapper.map(result)
      mapped.ok?.should be_true
      mapped.output.should contain("hello")
      mapped.output.should contain("image image/png 12 bytes")
      mapped.output.should contain(%("a":1))

      truncated = Mcp::Bridge::ResultMapper.map(bridge_ok("x" * 100), 10_i64)
      truncated.output.should contain("truncated by host")

      error = Mcp::Bridge::ResultMapper.map(
        Mcp::Protocol::Types::CallToolResult.new(
          [Mcp::Protocol::Types::ContentBlock.new("text", text: "boom")], true))
      error.ok?.should be_false
      error.error.as(String).should contain("boom")
    end

    it "schema 预校验失败不调用远端" do
      called = 0
      counting = ->(_name : String, _args : JSON::Any?) do
        called += 1
        bridge_ok("ok")
      end
      tool = Mcp::Bridge::McpTool.new(counting, "srv", bridge_tool("t"), Mcp::Bridge::ToolPolicy.defaults)
      ctx, store = bridge_ctx(Path[Dir.tempdir, "sebas-bridge-schema", Random::Secure.hex(4)])
      result = tool.run(JSON.parse(%({})), ctx)
      result.ok?.should be_false
      result.error.as(String).should contain("mcp invalid_arguments")
      called.should eq(0)
      store.close
    end

    it "白名单裁剪只保留放行项（fork 衰减同一口径）" do
      registry = Tools::Registry.new
      Mcp::Bridge.register(registry, caller, "srv",
        [Mcp::Bridge::RemoteTool.new(bridge_tool("a")), Mcp::Bridge::RemoteTool.new(bridge_tool("b"))])
      registry.restrict_to(["mcp.srv.a"])
      registry.names.should eq(["mcp.srv.a"])
    end

    it "E6 批量注册逐条隔离 NamingError/ConflictError，后续合法工具继续，不覆盖既有" do
      registry = Tools::Registry.new
      existing = Mcp::Bridge::McpTool.new(caller, "srv", bridge_tool("taken"),
        Mcp::Bridge::ToolPolicy.defaults)
      registry.register!(existing)
      bad = Mcp::Protocol::Types::Tool.new("bad`tool", JSON.parse(%({"type":"object"})))
      remotes = [
        Mcp::Bridge::RemoteTool.new(bad),
        Mcp::Bridge::RemoteTool.new(bridge_tool("taken")),
        Mcp::Bridge::RemoteTool.new(bridge_tool("good")),
        Mcp::Bridge::RemoteTool.new(bridge_tool("good")),
      ]
      outcomes = [] of Mcp::Bridge::RegistrationOutcome
      registered = Mcp::Bridge.register(registry, caller, "srv", remotes, outcomes: outcomes)
      registered.should eq(["mcp.srv.good"])
      outcomes.map(&.status).should eq(["hidden", "hidden", "registered", "hidden"])
      expected_codes = ["naming", "conflict", nil, "conflict"] of String?
      outcomes.map(&.error_code).should eq(expected_codes)
      registry.find("mcp.srv.taken").should eq(existing)
      registry.names.sort.should eq(["mcp.srv.good", "mcp.srv.taken"])
    end

    it "contextual Caller 接收 ToolContext 与独立 request_id；稳定映射 timeout/cancelled/outcome_unknown/auth" do
      seen_requests = [] of String
      seen_ctx = [] of Tools::ToolContext
      tool = Mcp::Bridge::McpTool.new(caller, "srv", bridge_tool("ctx"),
        Mcp::Bridge::ToolPolicy.defaults)
      tool.contextual_caller = ->(remote_name : String, args : JSON::Any?, ctx : Tools::ToolContext, request_id : String) do
        seen_requests << request_id
        seen_ctx << ctx
        bridge_ok("ctx:#{remote_name}:#{args.try(&.to_json)}")
      end
      ctx, store = bridge_ctx(Path[Dir.tempdir, "sebas-wp2-contextual", Random::Secure.hex(4)])
      result1 = tool.run(JSON.parse(%({"q":"one"})), ctx)
      result2 = tool.run(JSON.parse(%({"q":"two"})), ctx)
      result1.ok?.should be_true
      result2.ok?.should be_true
      seen_requests.size.should eq(2)
      seen_requests[0].should_not eq(seen_requests[1])
      seen_requests.all? { |rid| !rid.empty? }.should be_true
      seen_ctx.first.session_key.should eq(ctx.session_key)

      tool.contextual_caller = ->(_n : String, _a : JSON::Any?, _c : Tools::ToolContext, _r : String) do
        raise Mcp::Client::CallTimeoutError.new("timed out")
      end
      timed = tool.run(JSON.parse(%({"q":"x"})), ctx)
      timed.ok?.should be_false
      timed.code.should eq("mcp_timeout")
      timed.category.should eq(Tools::ErrorCategory::Transient)

      {
        Mcp::Client::CallCancelledError.new("c")      => {"mcp_cancelled", Tools::ErrorCategory::Permanent},
        Mcp::Client::CallOutcomeUnknownError.new("u") => {"mcp_outcome_unknown", Tools::ErrorCategory::OutcomeUnknown},
        Mcp::Client::CallAuthError.new("a")           => {"mcp_auth_failed", Tools::ErrorCategory::Permanent},
        Mcp::Client::CallBusyError.new("b")           => {"mcp_busy", Tools::ErrorCategory::Transient},
        Mcp::Client::CallUnavailableError.new("v")    => {"mcp_unavailable", Tools::ErrorCategory::Transient},
      }.each do |error, expected|
        mapped = Mcp::Bridge::ResultMapper.failure(Mcp::Bridge::ResultMapper.kind_for(error), error.message.to_s)
        {mapped.code, mapped.category}.should eq(expected)
      end
      store.close
    end
  end
end
