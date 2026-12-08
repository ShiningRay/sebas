require "spec"
require "file_utils"
require "../../src/platform/store/store"
require "../../src/agents/runtime"
require "../../src/providers/fake_provider"
require "../../src/providers/resilience"

# M7.5-WP5 端到端验收（#455）：重试与备用模型的 attempt 归属。
#
# 契约 tui-runtime-metrics.md §6.6 / §11：最终指标只取成功 attempt，
# retry_count 与 fallback_count 独立暴露；退避等待不进任何生成时长。
def retry_attribution_setup(tag : String)
  dir = Path[Dir.tempdir, "sebas-retry-attribution-spec", "#{tag}-#{Random::Secure.hex(3)}"]
  FileUtils.mkdir_p(dir)
  store = ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
  channels = ::Sebas::Channels::Registry.new
  executor = ::Sebas::Tools::Executor.new(::Sebas::Tools.default_registry(channels), channels)
  {store, executor}
end

private def attribution_usage : ::Sebas::Providers::Usage
  ::Sebas::Providers::Usage.new(
    input_tokens: 300_i64, output_tokens: 10_i64,
    cached_input_tokens: 150_i64, total_input_tokens: 300_i64
  )
end

module Sebas
  describe "重试与备用模型的 attempt 归属（M7.5-WP5 #455）" do
    it "同模型重试成功后只取成功 attempt 的指标，并暴露 retry_count" do
      store, executor = retry_attribution_setup("retry")
      primary = ::Sebas::Providers::FakeProvider.new("fake/primary")
      primary.stream_failures = ["upstream 429"]
      primary.stream_script = [["ignored"], ["final", " answer"]]
      primary.stream_usage = attribution_usage
      resilient = ::Sebas::Providers::ResilientProvider.new(
        [primary] of ::Sebas::Providers::Provider,
        ::Sebas::Providers::RetryPolicy.new(3, 1.millisecond, 2.milliseconds),
        ->(_delay : Time::Span) { nil }
      )

      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:retry@example.com", "turn:retry", 1_i64)
      messages = [::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:retry", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, resilient, executor, messages, task.id, "e1")

      reply.should eq("final answer")
      primary.calls.should eq(2)
      completed = events.last
      completed[0].should eq("llm.request.completed")
      payload = completed[1]
      payload["retry_count"].as_i.should eq(1)
      payload["fallback_count"].as_i.should eq(0)
      payload["model"].as_s.should eq("fake/primary")
      # 归属成功 attempt：TTFT 与吞吐来自第二段流，usage 是真实上报值
      payload["ttft_ms"].as_f.should be > 0
      payload["tokens_per_second"].as_f.should be > 0
      payload["cache_hit_rate"].as_f.should be_close(0.5, 1e-9)
    end

    it "备用模型接棒后 fallback_count 独立计数，重试次数不混入" do
      store, executor = retry_attribution_setup("fallback")
      primary = ::Sebas::Providers::FakeProvider.new("fake/primary")
      primary.stream_failures = ["primary down"]
      secondary = ::Sebas::Providers::FakeProvider.new("fake/secondary")
      secondary.stream_script = [["from", " secondary"]]
      secondary.stream_usage = attribution_usage
      resilient = ::Sebas::Providers::ResilientProvider.new(
        [primary.as(::Sebas::Providers::Provider), secondary.as(::Sebas::Providers::Provider)],
        ::Sebas::Providers::RetryPolicy.new(1, 1.millisecond, 2.milliseconds),
        ->(_delay : Time::Span) { nil }
      )

      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:fallback@example.com", "turn:fb", 1_i64)
      messages = [::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:fb", "turn", payload: "")
      reply = runtime.run(turn.session_key, turn, resilient, executor, messages, task.id, "e1")

      reply.should eq("from secondary")
      payload = events.last[1]
      payload["fallback_count"].as_i.should eq(1)
      payload["retry_count"].as_i.should eq(0)
      # 归属最终成功候选：model 是备用模型
      payload["model"].as_s.should eq("fake/secondary")
    end

    it "工具轮之间的空档不计入任何一次请求的生成时长" do
      store, executor = retry_attribution_setup("gap")
      provider = ::Sebas::Providers::FakeProvider.new("fake/gap")
      provider.stream_script = [["first"], ["second"]]

      runtime = ::Sebas::Agents::AgentRuntime.new(store, nil)
      events = [] of Tuple(String, ::JSON::Any)
      runtime.metrics_sink = ->(name : String, payload : ::JSON::Any) { events << {name, payload}; Nil }

      turn = ::Sebas::Agents::TurnContext.new("agent:main:acc:email:gap@example.com", "turn:gap", 1_i64)
      messages = [::Sebas::Providers::Message.new("user", "hi")]
      task = store.create_task("turn:gap", "turn", payload: "")
      runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e1")
      # 模拟工具执行/两轮之间的墙钟空档
      sleep 1.2.seconds
      runtime.run(turn.session_key, turn, provider, executor, messages, task.id, "e2")

      completions = events.select { |event| event[0] == "llm.request.completed" }
      completions.size.should eq(2)
      ids = completions.map(&.[1]["request_id"].as_s)
      ids.uniq.size.should eq(2)
      # 每个请求的生成时长只覆盖自己那段流（两个 delta 之间的间隔），
      # 不包含两次 run 之间 1.2s 的工具/空档时间。
      completions.each do |event|
        duration = event[1]["generation_ms"].as_f
        duration.should be <= 50
      end
    end
  end
end
