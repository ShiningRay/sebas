require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/agents/runtime"

# 会真发流式事件的 provider：complete 记次数（用于断言未装配指标时不走流式），
# stream 按事件自带的 at 依次下发，时间点可控。
class MetricsStreamProvider < ::Sebas::Providers::Provider
  getter complete_calls = 0
  getter stream_calls = 0

  def initialize(@model : String, @deltas : Array(String), @usage : ::Sebas::Providers::Usage?,
                 @failure : String? = nil)
    super(@model)
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    @complete_calls += 1
    ::Sebas::Providers::Completion.new(@deltas.join, nil)
  end

  def stream(messages : Array(::Sebas::Providers::Message), &block : ::Sebas::Providers::StreamEvent -> Nil) : Nil
    @stream_calls += 1
    started = Time.instant
    block.call(::Sebas::Providers::StreamStarted.new(started))
    at = started
    @deltas.each_with_index do |delta, index|
      at = started + ((index + 1) * 100).milliseconds
      block.call(::Sebas::Providers::StreamTextDelta.new(delta, at))
    end
    if code = @failure
      block.call(::Sebas::Providers::StreamFailed.new(
        code: code, message: "upstream said no", first_text_at: @deltas.empty? ? nil : started + 100.milliseconds
      ))
    else
      block.call(::Sebas::Providers::StreamCompleted.new(@usage, @deltas.empty? ? nil : started + 100.milliseconds))
    end
  end
end

def runtime_metrics_setup(tag : String)
  dir = Path[Dir.tempdir, "sebas-runtime-metrics-spec", "#{tag}-#{Random::Secure.hex(3)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  channels = ::Sebas::Channels::Registry.new
  executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
  {dir, store, executor, channels}
end

module Sebas
  describe "Runtime 指标事件（M7.5-WP2 #452）" do
    it "装配 sink 后发布 started/progress/completed，并把真实 usage 写进 llm.request.after" do
      dir, store, executor, _channels = runtime_metrics_setup("ok")
      usage = ::Sebas::Providers::Usage.new(
        input_tokens: 400_i64, output_tokens: 8_i64,
        cached_input_tokens: 200_i64, total_input_tokens: 400_i64
      )
      provider = MetricsStreamProvider.new("fake/metrics", ["final", " answer"], usage)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:metrics@example.com", "turn:m1", 1_i64)
      messages = [::Sebas::Providers::Message.new("system", "sys"), ::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:m1", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e1")

      reply.should eq("final answer")
      provider.stream_calls.should eq(1)
      provider.complete_calls.should eq(0)

      names = events.map(&.[0])
      names.first.should eq("llm.request.started")
      names.should contain("llm.request.progress")
      names.last.should eq("llm.request.completed")

      started = events.first[1]
      started["turn_id"].as_s.should eq("turn:m1")
      started["request_id"].as_s.starts_with?("turn:m1:r1:").should be_true
      completed = events.last[1]
      completed["usage"]["output_tokens"].as_i64.should eq(8)
      completed["ttft_ms"].as_f.should be > 0
      completed["tokens_per_second"].as_f.should be > 0
      FileUtils.rm_rf(dir)
    end

    it "失败路径发 llm.request.failed，且 reply 带 provider 错误" do
      dir, store, executor, _channels = runtime_metrics_setup("fail")
      provider = MetricsStreamProvider.new("fake/metrics", ["partial"], nil, failure: "stream_timeout")
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:fail@example.com", "turn:m2", 1_i64)
      messages = [::Sebas::Providers::Message.new("system", "sys"), ::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:m2", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e2")

      reply.should contain("upstream said no")
      events.last[0].should eq("llm.request.failed")
      events.last[1]["error_code"].as_s.should eq("stream_timeout")
      FileUtils.rm_rf(dir)
    end

    it "未装配 sink 时保持非流式 complete，且不发任何事件" do
      dir, store, executor, _channels = runtime_metrics_setup("off")
      provider = MetricsStreamProvider.new("fake/metrics", ["final answer"], nil)
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:off@example.com", "turn:m3", 1_i64)
      messages = [::Sebas::Providers::Message.new("system", "sys"), ::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:m3", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e3")

      reply.should eq("final answer")
      provider.complete_calls.should eq(1)
      provider.stream_calls.should eq(0)
      FileUtils.rm_rf(dir)
    end

    it "同一 turn 的多次 provider 调用拿到互不相同的 request_id" do
      dir, store, executor, _channels = runtime_metrics_setup("ids")
      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:ids@example.com", "turn:m4", 1_i64)
      messages = [::Sebas::Providers::Message.new("system", "sys"), ::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:m4", "turn", payload: "")
      # 两轮：第一轮模型要求工具调用（memory.save 已在默认注册表），第二轮终答。
      provider = RuntimeMetricsScripted.new("fake/metrics", [
        "```json\n{\"tool\": \"memory.save\", \"args\": {\"key\": \"m\", \"body\": \"v\"}}\n```",
        "done",
      ])
      runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e4")

      started = events.select { |(name, _)| name == "llm.request.started" }.map(&.[1]["request_id"].as_s)
      started.size.should be >= 2
      started.uniq.size.should eq(started.size)
      FileUtils.rm_rf(dir)
    end
  end
end

# 二轮脚本 provider（工具轮 + 终答轮），沿用流式默认实现。
class RuntimeMetricsScripted < ::Sebas::Providers::Provider
  def initialize(@model : String, @scripts : Array(String))
    super(@model)
    @count = 0
  end

  def complete(messages : Array(::Sebas::Providers::Message)) : ::Sebas::Providers::Completion
    idx = @count
    @count += 1
    ::Sebas::Providers::Completion.new(@scripts[idx]? || "script exhausted", nil)
  end
end
