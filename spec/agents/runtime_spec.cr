require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/agents/runtime"
require "../../src/providers/fake_provider"

# 脚本化 Provider：按调用次序返回预设响应（记录每轮请求消息序）
class RuntimeScriptedProvider < ::Sebas::Providers::Provider
  @scripts : Array(String)
  @count = 0
  getter seen_messages : Array(Array(::Sebas::Providers::Message))

  def initialize(model : String, scripts : Array(String))
    super(model)
    @scripts = scripts
    @seen_messages = [] of Array(::Sebas::Providers::Message)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @seen_messages << messages
    idx = @count
    @count += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end

# 始终返回指定 Completion 的 Provider：验证 provider 失败的用户可见回复。
class RuntimeErrorProvider < ::Sebas::Providers::Provider
  @completion : ::Sebas::Providers::Completion

  def initialize(model : String, @completion : ::Sebas::Providers::Completion)
    super(model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @completion
  end
end

module Sebas
  describe "AgentRuntime（M4.5-WP4）" do
    it "循环顺序固定：模型响应 → 工具调用 → 结果落库 → drain steer 注入 → 下一次模型调用" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeScriptedProvider.new("fake/runtime", [
        # 第一轮：发起工具调用
        "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"rt\", \"body\": \"r1\"}}\n```",
        # 第二轮：终答
        "final answer",
      ])
      drain_calls = [] of Tuple(String, String, Int64)
      drain = ->(session : String, turn_id : String, generation : Int64) do
        drain_calls << {session, turn_id, generation}
        ["[steer s1] mid-turn correction"] of String
      end
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, drain)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:rt@example.com", "turn:e1", 1_i64)
      messages = [::Sebas::Providers::Message.new("system", "sys")] +
                 [::Sebas::Providers::Message.new("user", "hello")]

      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      task = store.create_task("turn:e1", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e1")

      reply.should eq("final answer")
      # drain 只在有工具调用的轮发生（固定顺序：工具结果落库后注入）；
      # 终答轮无工具结果无 drain 点——无工具边界 turn 结束由 flush 收口
      drain_calls.size.should eq(1)
      drain_calls.first.should eq({turn.session_key, "turn:e1", 1_i64})

      # 注入时序：第二轮请求里工具结果之后才是 steer 消息（固定顺序证明）
      second_round = provider.seen_messages[1]
      texts = second_round.map(&.content)
      tool_idx = texts.index(&.starts_with?("tool result (memory.save)")).should_not be_nil
      steer_idx = texts.index(&.starts_with?("[steer s1]")).should_not be_nil
      tool_idx.as(Int32).should be < steer_idx.as(Int32)
      # steer 在 assistant 工具调用消息之后
      asst_idx = texts.index("checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"rt\", \"body\": \"r1\"}}\n```").should_not be_nil
      asst_idx.as(Int32).should be < steer_idx.as(Int32)
      store.close
    end

    it "steer 未装配（drain nil）：行为与 WP4 之前一致，不注入" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeScriptedProvider.new("fake/runtime", ["plain answer"])
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:rt2@example.com", "turn:e2", 1_i64)
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      reply = runtime.run(turn.session_key, turn, provider, executor,
        [::Sebas::Providers::Message.new("user", "hi")], nil, "e2")
      reply.should eq("plain answer")
      store.close
    end

    it "provider 模型不存在：回复可操作的中文提示，不回显原始错误" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeErrorProvider.new("deepseek-chat", ::Sebas::Providers::Completion.error(
        %(model unavailable: "deepseek-chat" (HTTP 404); available: auto/deepseek-v4.1-flash), retryable: false))
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:weixin:rt4@example.com", "turn:e4", 1_i64)
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      reply = runtime.run(turn.session_key, turn, provider, executor,
        [::Sebas::Providers::Message.new("user", "你好")], nil, "e4")
      reply.should contain("模型不可用：")
      reply.should contain("agents.main.model")
      reply.should contain("auto/deepseek-v4.1-flash")
      reply.should_not contain("(provider error")
      store.close
    end

    it "其它 provider 错误保持 (provider error: ...) 形态" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeErrorProvider.new("m", ::Sebas::Providers::Completion.error("provider HTTP 500", retryable: true))
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:weixin:rt5@example.com", "turn:e5", 1_i64)
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      reply = runtime.run(turn.session_key, turn, provider, executor,
        [::Sebas::Providers::Message.new("user", "hi")], nil, "e5")
      reply.should eq("(provider error: provider HTTP 500)")
      store.close
    end

    it "上游把“模型请求了会话外工具”当普通文本返回：回注给模型后继续一轮" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeScriptedProvider.new("free-first", [
        "(The model asked for a tool this session doesn't have.)",
        "我不知道你的身份。",
      ])
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:weixin:rt6@example.com", "turn:e6", 1_i64)
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      reply = runtime.run(turn.session_key, turn, provider, executor,
        [::Sebas::Providers::Message.new("user", "有bash工具吗？")], nil, "e6")
      reply.should eq("我不知道你的身份。")
      provider.seen_messages.size.should eq(2)
      second = provider.seen_messages[1].map(&.content)
      second[-2].should eq("(The model asked for a tool this session doesn't have.)")
      second.last.should eq(::Sebas::Providers::ErrorText.tool_unavailable_feedback)
      second.last.should contain("not available in this session")
      store.transcripts(turn.session_key).map(&.content).should contain(
        "unavailable tool: model attempted a tool not offered in this session; not executed")
      store.close
    end

    it "工具不可用回注后仍复现：轮数用尽才返回中文失败终答" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      provider = RuntimeScriptedProvider.new("free-first",
        Array.new(9) { "(The model asked for a tool this session doesn't have.)" })
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:weixin:rt7@example.com", "turn:e7", 1_i64)
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      reply = runtime.run(turn.session_key, turn, provider, executor,
        [::Sebas::Providers::Message.new("user", "有bash工具吗？")], nil, "e7")
      reply.should start_with("工具调用不可用：")
      reply.should contain("command.exec")
      reply.should contain("/new")
      reply.should_not contain("The model asked")
      provider.seen_messages.size.should eq(9)
      provider.seen_messages.last.map(&.content).last.should start_with("tool round limit")
      store.close
    end

    it "/stop 边界（M6.5-WP3 #266）：已标记停止则不发起 provider 调用；工具启动前复查命中不执行工具" do
      dir = Path[Dir.tempdir, "sebas-runtime-spec", Random::Secure.hex(4)]
      FileUtils.mkdir_p(dir)
      store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
      channels = ::Sebas::Channels::Registry.new
      executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:rt3@example.com", "turn:e3", 1_i64)

      # 边界一：进入循环前已标记 → provider 一次都不调用
      never = RuntimeScriptedProvider.new("fake/runtime", ["should not be reached"])
      stopped_runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil,
        ->(_session : String, _turn : String) { true })
      reply = stopped_runtime.run(turn.session_key, turn, never, executor,
        [::Sebas::Providers::Message.new("user", "hi")], nil, "e3")
      reply.should eq(::Sebas::Agents::AgentRuntime::STOPPED_TEXT)
      never.seen_messages.size.should eq(0)

      # 边界二：provider 返回工具调用后、工具启动前复查命中 → 不执行工具
      tool_provider = RuntimeScriptedProvider.new("fake/runtime", [
        "checking\n```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"k3\", \"body\": \"b\"}}\n```",
        "should not be reached",
      ])
      checks = 0
      tool_runtime = ::Sebas::Agents::AgentRuntime.new(store, nil, nil,
        ->(_session : String, _turn : String) do
          checks += 1
          checks >= 2 # 第一次（轮首）放行，第二次（工具启动前）命中
        end)
      reply = tool_runtime.run(turn.session_key, turn, tool_provider, executor,
        [::Sebas::Providers::Message.new("user", "hi")], nil, "e3")
      reply.should eq(::Sebas::Agents::AgentRuntime::STOPPED_TEXT)
      store.memo_get("k3").should be_nil
      store.transcripts(turn.session_key).map(&.content).should contain("memory.save: cancelled (turn stopped)")
      store.close
    end
  end
end
