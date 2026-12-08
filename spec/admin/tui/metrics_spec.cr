require "spec"
require "json"
require "../../../src/admin/tui/metrics_state"

# 实时 LLM 指标状态（M7.5-WP4 #454，契约 tui-runtime-metrics.md §6.6/§8）。
# 覆盖：请求生命周期折叠、迟到事件、会话隔离、stale、快照去重与最近 5 次均值。
module Sebas
  module Admin
    module TUI
      def self.metrics_payload(json : String) : Hash(String, JSON::Any)
        JSON.parse(json).as_h
      end

      STARTED_JSON = <<-JSON
        {
          "request_id": "req-1", "session_key": "agent:main:local:tui:alice",
          "turn_id": "t-1", "round": 1, "provider": "fake", "model": "fake/main",
          "message_count": 3, "started_at": "2026-12-08T06:00:00Z"
        }
        JSON

      COMPLETED_JSON = <<-JSON
        {
          "request_id": "req-1", "session_key": "agent:main:local:tui:alice",
          "turn_id": "t-1", "round": 1, "duration_ms": 1200, "ttft_ms": 420,
          "generation_ms": 780, "tokens_per_second": 38.2, "cache_hit_rate": 0.25,
          "model": "fake/main",
          "usage": {"input_tokens": 1200, "output_tokens": 320,
                    "cached_input_tokens": 300, "cache_creation_input_tokens": 0,
                    "thinking_tokens": 0, "total_input_tokens": 1500}
        }
        JSON

      describe "实时指标状态（#454）" do
        it "折叠 started → progress → completed 的生命周期" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", metrics_payload(STARTED_JSON), at: base)
            .should eq(:applied)
          metrics.active?.should be_true
          metrics.request_id.should eq("req-1")
          metrics.model.should eq("fake/main")

          # 进行中不估算上下文 tokens：progress 不带 usage，ctx 必须仍为 n/a
          metrics.apply("event.llm.request.progress", metrics_payload(STARTED_JSON), at: base)
          metrics.context_tokens.should be_nil

          metrics.apply("event.llm.request.completed", metrics_payload(COMPLETED_JSON), at: base)
            .should eq(:applied)
          metrics.active?.should be_false
          metrics.ttft_ms.should eq(420_i64)
          metrics.tokens_per_second.should eq(38.2)
          metrics.cache_hit_rate.should eq(0.25)
          metrics.context_tokens.should eq(1500_i64)
          metrics.output_tokens.should eq(320_i64)
          metrics.last_request_id.should eq("req-1")
        end

        it "丢弃迟到的旧请求 progress 与终态事件" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", metrics_payload(STARTED_JSON), at: base)
          # 新一轮换了 request_id（turn 内重试）
          retried = metrics_payload(STARTED_JSON).merge({"request_id" => JSON::Any.new("req-2")})
          metrics.apply("event.llm.request.started", retried, at: base).should eq(:applied)

          stale_progress = metrics_payload(STARTED_JSON)
          metrics.apply("event.llm.request.progress", stale_progress, at: base)
            .should eq(:ignored)
          metrics.apply("event.llm.request.completed", metrics_payload(COMPLETED_JSON), at: base)
            .should eq(:ignored)
          metrics.request_id.should eq("req-2")
          metrics.ttft_ms.should be_nil
        end

        it "failed 记错误码且不进最近 5 次均值" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", metrics_payload(STARTED_JSON), at: base)
          failed = %({"request_id": "req-1", "error_code": "transport"})
          metrics.apply("event.llm.request.failed", metrics_payload(failed), at: base)
            .should eq(:applied)
          metrics.error_code.should eq("transport")
          metrics.ttft_ms.should be_nil
          metrics.recent_samples.should eq(0)
          metrics.recent_ttft_ms.should be_nil
        end

        it "最近 5 次窗口有界，均值只对带值样本求平均" do
          metrics = LlmMetrics.new
          base = Time.instant
          6.times do |index|
            started = metrics_payload(STARTED_JSON).merge({"request_id" => JSON::Any.new("req-#{index}")})
            metrics.apply("event.llm.request.started", started, at: base)
            completed = metrics_payload(COMPLETED_JSON).merge({
              "request_id"        => JSON::Any.new("req-#{index}"),
              "ttft_ms"           => JSON::Any.new((100 + index * 10).to_i64),
              "tokens_per_second" => JSON::Any.new(index.zero? ? nil : 30.0 + index),
            })
            metrics.apply("event.llm.request.completed", completed, at: base)
          end
          metrics.recent_samples.should eq(5)
          # 最近 5 次是 req-1..req-5：ttft 110..150 → 均值 130
          metrics.recent_ttft_ms.should eq(130.0)
          # tokens_per_second 全部有值：31..35 → 均值 33
          metrics.recent_tokens_per_second.should eq(33.0)
        end

        it "事件断流超过阈值标 stale" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", metrics_payload(STARTED_JSON), at: base)
          metrics.stale?(base + 1.second).should be_false
          metrics.stale?(base + LlmMetrics::STALE_AFTER + 1.second).should be_true
        end

        it "按会话隔离：一个会话的请求不影响另一个会话" do
          book = MetricsBook.new
          book.apply("event.llm.request.started", metrics_payload(STARTED_JSON))
          other = metrics_payload(STARTED_JSON).merge({
            "request_id"  => JSON::Any.new("req-9"),
            "session_key" => JSON::Any.new("agent:ops:local:tui:alice"),
          })
          book.apply("event.llm.request.started", other)

          book.for("agent:main:local:tui:alice").request_id.should eq("req-1")
          book.for("agent:ops:local:tui:alice").request_id.should eq("req-9")
          book.for("agent:none:local:tui:alice").request_id.should be_nil
        end

        it "快照按 last_request_id 去重，首次应用补齐最近 5 次均值" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", metrics_payload(STARTED_JSON), at: base)
          metrics.apply("event.llm.request.completed", metrics_payload(COMPLETED_JSON), at: base)

          snapshot = <<-JSON
            {
              "session_key": "agent:main:local:tui:alice", "active": false,
              "last_request_id": "req-1",
              "request": {"request_id": "req-1", "provider": "fake", "model": "fake/main", "round": 1},
              "recent_5": {"samples": 3, "avg_ttft_ms": 390.0,
                            "avg_tokens_per_second": 36.5, "avg_cache_hit_rate": 0.2}
            }
            JSON
          # 同一 last_request_id：已经应用过，忽略（不回退刚收到的新值）
          metrics.apply_snapshot(metrics_payload(snapshot), at: base).should eq(:ignored)

          newer = metrics_payload(snapshot).merge({"last_request_id" => JSON::Any.new("req-2")})
          metrics.apply_snapshot(newer, at: base).should eq(:applied)
          metrics.reconciled?.should be_true
          metrics.recent_samples.should eq(3)
          metrics.recent_ttft_ms.should eq(390.0)
          metrics.recent_tokens_per_second.should eq(36.5)
        end
      end
    end
  end
end
