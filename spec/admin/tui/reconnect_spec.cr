require "spec"
require "../../../src/admin/tui/metrics_state"
require "../../../src/admin/tui/widget/metrics_bar"

# M7.5-WP5 端到端验收（#455）：TUI 断线重连与 attempt 计数展示。
#
# 契约 tui-runtime-metrics.md §8.3 / §11：重连从快照恢复，同一 last_request_id
# 不重复累计、不串会话；retry/fallback 次数独立展示。
SESSION_A = "agent:main:acc:email:reconnect@example.com"
SESSION_B = "agent:main:acc:email:nousage@example.com"
SESSION_C = "agent:main:acc:email:counts@example.com"

private def reconnect_event(session : String, id : String,
                            extra = {} of String => JSON::Any) : Hash(String, JSON::Any)
  base = {
    "request_id"  => JSON::Any.new(id),
    "session_key" => JSON::Any.new(session),
    "model"       => JSON::Any.new("fake/reconnect"),
  }
  extra.each { |key, value| base[key] = value }
  base
end

private def reconnect_snapshot(session : String, last_id : String,
                               request = nil.as(Hash(String, JSON::Any)?)) : Hash(String, JSON::Any)
  payload = {
    "session_key"     => JSON::Any.new(session),
    "last_request_id" => JSON::Any.new(last_id),
    "active"          => JSON::Any.new(request.nil? ? false : true),
    "recent_5"        => JSON::Any.new({
      "samples"               => JSON::Any.new(1_i64),
      "avg_ttft_ms"           => JSON::Any.new(120.0),
      "avg_tokens_per_second" => JSON::Any.new(40.0),
    } of String => JSON::Any),
  } of String => JSON::Any
  payload["request"] = JSON::Any.new(request) if request
  payload
end

module Sebas
  describe "TUI 断线重连与计数展示（M7.5-WP5 #455）" do
    it "重连快照与已应用的 last_request_id 相同则忽略，不重复累计" do
      book = ::Sebas::Admin::TUI::MetricsBook.new
      at = Time.instant
      book.apply("event.llm.request.started", reconnect_event(SESSION_A, "req-1"), at: at)
      book.apply("event.llm.request.completed",
        reconnect_event(SESSION_A, "req-1", {
          "ttft_ms"           => JSON::Any.new(120.0),
          "tokens_per_second" => JSON::Any.new(40.0),
          "retry_count"       => JSON::Any.new(1_i64),
          "fallback_count"    => JSON::Any.new(0_i64),
        }), at: at)

      book.apply_snapshot(reconnect_snapshot(SESSION_A, "req-1"), at: at).should eq(:ignored)

      metrics = book.for(SESSION_A)
      metrics.ttft_ms.should eq(120)
      metrics.recent_samples.should eq(1)
      metrics.retry_count.should eq(1)
    end

    it "重连快照推进到新请求时应用，并带出 retry/fallback 计数" do
      book = ::Sebas::Admin::TUI::MetricsBook.new
      at = Time.instant
      book.apply("event.llm.request.started", reconnect_event(SESSION_A, "req-1"), at: at)
      book.apply("event.llm.request.completed", reconnect_event(SESSION_A, "req-1"), at: at)

      request = {
        "request_id"     => JSON::Any.new("req-2"),
        "provider"       => JSON::Any.new("ResilientProvider"),
        "model"          => JSON::Any.new("fake/backup"),
        "round"          => JSON::Any.new(2_i64),
        "retry_count"    => JSON::Any.new(2_i64),
        "fallback_count" => JSON::Any.new(1_i64),
      } of String => JSON::Any
      book.apply_snapshot(reconnect_snapshot(SESSION_A, "req-2", request), at: at).should eq(:applied)

      metrics = book.for(SESSION_A)
      metrics.request_id.should eq("req-2")
      metrics.model.should eq("fake/backup")
      metrics.retry_count.should eq(2)
      metrics.fallback_count.should eq(1)
      metrics.active?.should be_true
    end

    it "两个会话各自恢复，互不串数据" do
      book = ::Sebas::Admin::TUI::MetricsBook.new
      at = Time.instant
      book.apply("event.llm.request.started", reconnect_event(SESSION_A, "a-1"), at: at)
      book.apply("event.llm.request.started", reconnect_event(SESSION_B, "b-1"), at: at)

      book.for(SESSION_A).request_id.should eq("a-1")
      book.for(SESSION_B).request_id.should eq("b-1")
    end

    it "缺 usage 时缓存命中率与上下文 tokens 显示 n/a，不折叠成 0" do
      book = ::Sebas::Admin::TUI::MetricsBook.new
      at = Time.instant
      book.apply("event.llm.request.started", reconnect_event(SESSION_B, "req-n"), at: at)
      book.apply("event.llm.request.completed",
        reconnect_event(SESSION_B, "req-n", {
          "ttft_ms"           => JSON::Any.new(80.0),
          "tokens_per_second" => JSON::Any.new(25.0),
          "usage"             => JSON::Any.new({} of String => JSON::Any),
          "retry_count"       => JSON::Any.new(0_i64),
          "fallback_count"    => JSON::Any.new(0_i64),
        }), at: at)

      metrics = book.for(SESSION_B)
      metrics.cache_hit_rate.should be_nil
      metrics.context_tokens.should be_nil
      lines = ::Sebas::Admin::TUI::Widget::MetricsBar.render(metrics, 100)
      lines.first.text.should contain("cache n/a")
      lines.first.text.should contain("ctx n/a")
    end

    it "展开态展示重试与备用次数" do
      book = ::Sebas::Admin::TUI::MetricsBook.new
      at = Time.instant
      book.apply("event.llm.request.started", reconnect_event(SESSION_C, "req-c"), at: at)
      book.apply("event.llm.request.completed",
        reconnect_event(SESSION_C, "req-c", {
          "ttft_ms"           => JSON::Any.new(90.0),
          "tokens_per_second" => JSON::Any.new(30.0),
          "retry_count"       => JSON::Any.new(2_i64),
          "fallback_count"    => JSON::Any.new(1_i64),
        }), at: at)

      metrics = book.for(SESSION_C)
      metrics.toggle_expanded.should be_true
      lines = ::Sebas::Admin::TUI::Widget::MetricsBar.render(metrics, 120)
      joined = lines.map(&.text).join("\n")
      joined.should contain("重试 2")
      joined.should contain("备用 1")
    end
  end
end
