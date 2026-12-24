require "spec"
require "file_utils"
require "log/spec"
require "../../src/platform/store/store"
require "../../src/agents/runtime"
require "../../src/providers/fake_provider"
require "../../src/providers/resilience"
require "../../src/channels/registry"
require "../../src/tools/executor"

def rus_setup(tag : String)
  dir = Path[Dir.tempdir, "sebas-runtime-usage-spec", "#{tag}-#{Random::Secure.hex(3)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  channels = ::Sebas::Channels::Registry.new
  executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
  {dir, store, executor}
end

def rus_usage(total : Int64? = 300_i64) : ::Sebas::Providers::Usage
  ::Sebas::Providers::Usage.new(input_tokens: total, output_tokens: 10_i64, total_input_tokens: total)
end

def rus_run(runtime : ::Sebas::Agents::AgentRuntime, provider : ::Sebas::Providers::Provider,
            executor : ::Sebas::Tools::Executor, store : ::Sebas::Platform::Store::Store,
            turn_id : String, messages : Array(::Sebas::Providers::Message)? = nil) : String
  session = "agent:main:acc:email:runtime-usage@example.com"
  task = store.create_task(turn_id, "turn", payload: "")
  turn = ::Sebas::Agents::TurnContext.new(session, turn_id, 1_i64)
  runtime.run(session, turn, provider, executor,
    messages || [::Sebas::Providers::Message.new("user", "hi")], task.id, "e-#{turn_id}")
end

module Sebas
  describe "AgentRuntime usage 出口与校准事件（M11.6-WP3 #982，契约 §4.4/E11/E12）" do
    it "E11 未装配 metrics_sink 时 on_usage 仍走流式并拿到 usage；TUI 指标不发" do
      _dir, store, executor = rus_setup("on-usage-only")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["complete-reply"])
      provider.stream_script = [["stream-reply"]]
      provider.stream_usage = rus_usage(300_i64)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      calls = [] of Tuple(String, Int32, String, ::Sebas::Providers::Usage)
      runtime.on_usage = ->(session : String, round : Int32, model : String, usage : ::Sebas::Providers::Usage) do
        calls << {session, round, model, usage}
        nil
      end

      reply = rus_run(runtime, provider, executor, store, "turn:rus-e11-on")
      reply.should eq("stream-reply")
      provider.calls.should eq(1)
      calls.size.should eq(1)
      session, round, model, usage = calls.first
      session.should eq("agent:main:acc:email:runtime-usage@example.com")
      round.should eq(1)
      model.should eq("fake/chat")
      usage.total_input_tokens.should eq(300_i64)
    end

    it "E11 on_usage 与 metrics_sink 都未装配时保持非流式 complete" do
      _dir, store, executor = rus_setup("both-off")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["complete-reply"])
      provider.stream_script = [["stream-reply"]]
      provider.stream_usage = rus_usage(300_i64)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)

      reply = rus_run(runtime, provider, executor, store, "turn:rus-e11-off")
      reply.should eq("complete-reply")
      provider.calls.should eq(1)
    end

    it "on_usage 与 metrics_sink 同时装配时两者都生效（只走一次流式调用）" do
      _dir, store, executor = rus_setup("both-on")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat", ["complete-reply"])
      provider.stream_script = [["stream-reply"]]
      provider.stream_usage = rus_usage(300_i64)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }
      calls = [] of Int32
      runtime.on_usage = ->(_session : String, round : Int32, _model : String, _usage : ::Sebas::Providers::Usage) do
        calls << round
        nil
      end

      reply = rus_run(runtime, provider, executor, store, "turn:rus-both")
      reply.should eq("stream-reply")
      provider.calls.should eq(1)
      events.map(&.[0]).should contain("llm.request.started")
      events.map(&.[0]).should contain("llm.request.completed")
      calls.should eq([1])
    end

    it "回调抛异常只 warn、不影响 turn 与回复" do
      _dir, store, executor = rus_setup("callback-raise")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat")
      provider.stream_script = [["stream-reply"]]
      provider.stream_usage = rus_usage(300_i64)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      runtime.on_usage = ->(_session : String, _round : Int32, _model : String, _usage : ::Sebas::Providers::Usage) do
        raise "usage callback boom"
      end

      reply = ""
      ::Log.capture("sebas.agents.runtime", :warn) do |logs|
        reply = rus_run(runtime, provider, executor, store, "turn:rus-raise")
        logs.check(:warn, /usage callback failed/)
      end
      reply.should eq("stream-reply")
    end

    it "E10 请求失败或 provider 未回报 usage 时不回调" do
      _dir, store, executor = rus_setup("no-usage")
      calls = [] of Int32

      failed = ::Sebas::Providers::FakeProvider.new("fake/chat")
      failed.stream_failures = ["upstream down"]
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      runtime.on_usage = ->(_session : String, round : Int32, _model : String, _usage : ::Sebas::Providers::Usage) do
        calls << round
        nil
      end
      reply = rus_run(runtime, failed, executor, store, "turn:rus-failed")
      reply.should contain("upstream down")
      calls.should be_empty

      missing = ::Sebas::Providers::FakeProvider.new("fake/chat")
      missing.stream_script = [["ok"]]
      reply = rus_run(runtime, missing, executor, store, "turn:rus-missing-usage")
      reply.should eq("ok")
      calls.should be_empty
    end

    it "E10 total_input_tokens 缺失时回调收到 usage 但字段为 nil（网关据此不更新样本）" do
      _dir, store, executor = rus_setup("missing-total")
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat")
      provider.stream_script = [["ok"]]
      provider.stream_usage = rus_usage(nil)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      totals = [] of Int64?
      runtime.on_usage = ->(_session : String, _round : Int32, _model : String, usage : ::Sebas::Providers::Usage) do
        totals << usage.total_input_tokens
        nil
      end

      reply = rus_run(runtime, provider, executor, store, "turn:rus-missing-total")
      reply.should eq("ok")
      totals.should eq([nil])
    end

    it "备用模型接棒时回调 model 取实际成功 attempt 的模型" do
      _dir, store, executor = rus_setup("fallback-model")
      primary = ::Sebas::Providers::FakeProvider.new("fake/primary")
      primary.stream_failures = ["primary down"]
      secondary = ::Sebas::Providers::FakeProvider.new("fake/secondary")
      secondary.stream_script = [["secondary reply"]]
      secondary.stream_usage = rus_usage(300_i64)
      resilient = ::Sebas::Providers::ResilientProvider.new(
        [primary.as(::Sebas::Providers::Provider), secondary.as(::Sebas::Providers::Provider)],
        ::Sebas::Providers::RetryPolicy.new(1, 1.millisecond, 2.milliseconds),
        ->(_delay : Time::Span) { nil }
      )
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      calls = [] of Tuple(String, Int32, Int64?)
      runtime.on_usage = ->(_session : String, round : Int32, model : String, usage : ::Sebas::Providers::Usage) do
        calls << {model, round, usage.total_input_tokens}
        nil
      end

      reply = rus_run(runtime, resilient, executor, store, "turn:rus-fallback")
      reply.should eq("secondary reply")
      calls.size.should eq(1)
      calls.first[0].should eq("fake/secondary")
      calls.first[1].should eq(1)
      calls.first[2].should eq(300_i64)
      runtime.last_usage_fallback_count.should eq(1)
    end

    it "E12 工具轮与末轮每轮都回调并携带 round，供网关只取首轮配对" do
      _dir, store, executor = rus_setup("tool-rounds")
      tool_json = "```json\n{\"tool\": \"session.read\", \"args\": {}}\n```"
      provider = ::Sebas::Providers::FakeProvider.new("fake/chat")
      provider.stream_script = [[tool_json], [tool_json], [tool_json], ["final answer"]]
      provider.stream_usage = rus_usage(300_i64)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      rounds = [] of Int32
      runtime.on_usage = ->(_session : String, round : Int32, _model : String, _usage : ::Sebas::Providers::Usage) do
        rounds << round
        nil
      end

      reply = rus_run(runtime, provider, executor, store, "turn:rus-rounds")
      reply.should eq("final answer")
      rounds.should eq([1, 2, 3, 4])
      provider.calls.should eq(4)
    end
  end
end
