require "spec"
require "json"
require "../../src/agents/request_metrics"

# 收集指标事件：名称 + 载荷，断言里既能查顺序也能查泄漏。
def metrics_events(sink_events : Array(Tuple(String, ::JSON::Any))) : Proc(String, ::JSON::Any, Nil)
  ->(name : String, payload : ::JSON::Any) { sink_events << {name, payload}; Nil }
end

def metrics_tracker(events : Array(Tuple(String, ::JSON::Any)),
                    started_at : Time::Instant) : ::Sebas::Agents::RequestMetrics::Tracker
  ::Sebas::Agents::RequestMetrics::Tracker.new(
    request_id: "turn:1:r1:1",
    session_key: "agent:main:local:tui:operator",
    turn_id: "turn:1",
    round: 1,
    provider: "FakeProvider",
    model: "fake/model",
    sink: metrics_events(events),
    started_at: started_at,
  )
end

module Sebas
  describe "LLM 请求指标（M7.5-WP2 #452，契约 §7）" do
    it "开始事件带稳定身份，且不含正文" do
      events = [] of Tuple(String, ::JSON::Any)
      start = Time.instant
      tracker = metrics_tracker(events, start)
      tracker.start(3)
      name, payload = events.first
      name.should eq("llm.request.started")
      payload["request_id"].as_s.should eq("turn:1:r1:1")
      payload["session_key"].as_s.should eq("agent:main:local:tui:operator")
      payload["turn_id"].as_s.should eq("turn:1")
      payload["round"].as_i.should eq(1)
      payload["provider"].as_s.should eq("FakeProvider")
      payload["model"].as_s.should eq("fake/model")
      payload["message_count"].as_i.should eq(3)
      payload["started_at"].as_s.should contain("T")
    end

    it "进度首个 token 立即发、其后按 200ms 节流" do
      events = [] of Tuple(String, ::JSON::Any)
      start = Time.instant
      tracker = metrics_tracker(events, start)
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("你", at: start + 100.milliseconds))
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("好", at: start + 150.milliseconds))
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("。", at: start + 700.milliseconds))
      progress = events.select { |(name, _)| name == "llm.request.progress" }
      progress.size.should eq(2)
      progress.first[1]["estimated_output_tokens"].as_i.should be >= 1
      # 首个进度立即发，第二次在 700ms 处越过节流窗口
      progress.last[1]["elapsed_ms"].as_i64.should eq(700)
    end

    it "完成事件携带 TTFT、生成时长、usage 与 tokens/s" do
      events = [] of Tuple(String, ::JSON::Any)
      start = Time.instant
      tracker = metrics_tracker(events, start)
      usage = ::Sebas::Providers::Usage.new(
        input_tokens: 400_i64, output_tokens: 10_i64,
        cached_input_tokens: 100_i64, total_input_tokens: 400_i64
      )
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("hello ", at: start + 100.milliseconds))
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("world", at: start + 600.milliseconds))
      tracker.observe(::Sebas::Providers::StreamCompleted.new(usage, start + 100.milliseconds))
      tracker.finish

      name, payload = events.find! { |(n, _)| n == "llm.request.completed" }
      name.should eq("llm.request.completed")
      payload["ttft_ms"].as_f.should be_close(100.0, 0.5)
      payload["generation_ms"].as_f.should be_close(500.0, 0.5)
      payload["tokens_per_second"].as_f.should be_close(20.0, 0.1)
      payload["cache_hit_rate"].as_f.should be_close(0.25, 0.001)
      payload["usage"]["output_tokens"].as_i64.should eq(10)
      tracker.text.should eq("hello world")
      tracker.completion.ok?.should be_true
    end

    it "失败事件只带 error_code 与已测得 TTFT，不带 usage" do
      events = [] of Tuple(String, ::JSON::Any)
      start = Time.instant
      tracker = metrics_tracker(events, start)
      tracker.observe(::Sebas::Providers::StreamTextDelta.new("部分", at: start + 50.milliseconds))
      tracker.observe(::Sebas::Providers::StreamFailed.new(
        code: "stream_timeout", message: "upstream idle", first_text_at: start + 50.milliseconds
      ))
      tracker.finish

      name, payload = events.last
      name.should eq("llm.request.failed")
      payload["error_code"].as_s.should eq("stream_timeout")
      payload["ttft_ms"].as_f.should be_close(50.0, 0.5)
      payload["usage"]?.should be_nil
      tracker.completion.ok?.should be_false
    end

    it "任何事件都不携带正文内容" do
      events = [] of Tuple(String, ::JSON::Any)
      start = Time.instant
      secret = "SECRET-BODY-TEXT"
      tracker = metrics_tracker(events, start)
      tracker.start(1)
      tracker.observe(::Sebas::Providers::StreamTextDelta.new(secret, at: start + 10.milliseconds))
      tracker.observe(::Sebas::Providers::StreamCompleted.new(nil, start + 10.milliseconds))
      tracker.finish
      events.each do |(_, payload)|
        payload.to_json.should_not contain(secret)
      end
    end

    it "估算口径：CJK 每字 1 token，其余 4 字符 1 token" do
      ::Sebas::Agents::RequestMetrics.estimate_tokens("中文四字").should eq(4)
      ::Sebas::Agents::RequestMetrics.estimate_tokens("abcd").should eq(1)
      ::Sebas::Agents::RequestMetrics.estimate_tokens("abcde").should eq(2)
      ::Sebas::Agents::RequestMetrics.estimate_tokens("").should eq(0)
    end
  end
end
