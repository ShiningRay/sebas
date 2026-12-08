require "spec"
require "json"
require "../../../src/admin/tui/metrics_state"
require "../../../src/admin/tui/widget/metrics_bar"

# 指标栏渲染（M7.5-WP4 #454）：折叠一行、展开四行、n/a 与 stale、窄终端降级。
module Sebas
  module Admin
    module TUI
      def self.bar_payload(json : String) : Hash(String, JSON::Any)
        JSON.parse(json).as_h
      end

      BAR_STARTED = <<-JSON
        {"request_id": "req-1", "session_key": "agent:main:local:tui:alice",
         "round": 1, "provider": "fake", "model": "fake/main"}
        JSON

      BAR_COMPLETED = <<-JSON
        {"request_id": "req-1", "session_key": "agent:main:local:tui:alice",
         "ttft_ms": 420, "tokens_per_second": 38.2, "cache_hit_rate": 0.25,
         "model": "fake/main",
         "usage": {"input_tokens": 1200, "output_tokens": 320, "total_input_tokens": 1500}}
        JSON

      def self.bar_metrics : LlmMetrics
        metrics = LlmMetrics.new
        base = Time.instant
        metrics.apply("event.llm.request.started", bar_payload(BAR_STARTED), at: base)
        metrics.apply("event.llm.request.completed", bar_payload(BAR_COMPLETED), at: base)
        metrics
      end

      describe "指标栏渲染（#454）" do
        it "没有会话时不占行" do
          Widget::MetricsBar.render(nil, 80).should be_empty
        end

        it "无数据时显示 n/a 而不是 0" do
          line = Widget::MetricsBar.render(LlmMetrics.new, 80).first.text
          line.should contain("指标 n/a")
          line.should contain("[Ctrl-L]")
        end

        it "折叠态一行内给出 ctx / ttft / tok/s / cache" do
          lines = Widget::MetricsBar.render(bar_metrics, 100)
          lines.size.should eq(1)
          text = lines.first.text
          text.should contain("ctx 1.5k")
          text.should contain("ttft 420ms")
          text.should contain("38.2 tok/s")
          text.should contain("cache 25%")
        end

        it "进行中与失败各自有后缀" do
          active = LlmMetrics.new
          active.apply("event.llm.request.started", bar_payload(BAR_STARTED))
          Widget::MetricsBar.render(active, 100).first.text.should contain("进行中")

          failed = LlmMetrics.new
          failed.apply("event.llm.request.started", bar_payload(BAR_STARTED))
          failed.apply("event.llm.request.failed",
            bar_payload(%({"request_id": "req-1", "error_code": "transport"})))
          Widget::MetricsBar.render(failed, 100).first.text.should contain("失败 transport")
        end

        it "展开态追加模型、最近均值与对账状态" do
          metrics = bar_metrics
          metrics.toggle_expanded.should be_true
          lines = Widget::MetricsBar.render(metrics, 100)
          lines.size.should eq(4)
          lines[1].text.should contain("模型 fake/main")
          lines[1].text.should contain("provider fake")
          lines[2].text.should contain("最近 1 次")
          lines[2].text.should contain("420ms")
          lines[3].text.should contain("收起")
        end

        it "窄终端只保留吞吐，让位给对话区" do
          text = Widget::MetricsBar.render(bar_metrics, Widget::MetricsBar::MIN_WIDTH - 1).first.text
          text.should contain("38.2 tok/s")
          text.should_not contain("cache")
        end

        it "陈旧事件标 stale" do
          metrics = LlmMetrics.new
          base = Time.instant
          metrics.apply("event.llm.request.started", bar_payload(BAR_STARTED), at: base)
          metrics.apply("event.llm.request.completed", bar_payload(BAR_COMPLETED), at: base)
          # 用 stale 判定的边界推进时间：直接构造一个更早的更新时刻不现实，
          # 这里用 sleep 不可取，故按 STALE_AFTER 语义注入「旧时间」的快照。
          snapshot = <<-JSON
            {
              "session_key": "agent:main:local:tui:alice", "active": false,
              "last_request_id": "req-2",
              "recent_5": {"samples": 1, "avg_ttft_ms": 420.0,
                            "avg_tokens_per_second": 38.2, "avg_cache_hit_rate": 0.25}
            }
            JSON
          metrics.apply_snapshot(bar_payload(snapshot),
            at: Time.instant - LlmMetrics::STALE_AFTER - 1.second)
          Widget::MetricsBar.render(metrics, 100).first.text.should contain("stale")
        end
      end
    end
  end
end
