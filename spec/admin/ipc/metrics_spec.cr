require "spec"
require "file_utils"
require "random"
require "../../../src/admin/ipc/server"
require "../../../src/admin/tui/client"
require "../../../src/platform/store/store"
require "../../../src/platform/config/schema"
require "../../../src/sessions/scheduling/steer"
require "../../../src/sessions/compaction/compactor"
require "../../../src/sessions/compaction/idle_sealer"
require "../../../src/sessions/lifecycle/lifecycle"
require "../../../src/agents/agents"
require "../../../src/orchestration/approvals/approvals"
require "../../../src/orchestration/runs_view"

def metrics_store : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-ipc-metrics-spec", Random::Secure.hex(4)]
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def metrics_payload(fields : Hash(String, JSON::Any)) : ::JSON::Any
  JSON::Any.new(fields)
end

def metrics_event(name : String, session_key : String, request_id : String,
                  extra : Hash(String, JSON::Any) = {} of String => JSON::Any) : ::JSON::Any
  base = {
    "request_id"  => JSON::Any.new(request_id),
    "session_key" => JSON::Any.new(session_key),
    "turn_id"     => JSON::Any.new("turn:#{request_id}"),
    "round"       => JSON::Any.new(1_i64),
    "model"       => JSON::Any.new("fake/model"),
  } of String => JSON::Any
  extra.each { |key, value| base[key] = value }
  metrics_payload(base)
end

def metrics_completed(session_key : String, request_id : String, ttft : Float64,
                      rate : Float64, input : Int64, output : Int64) : ::JSON::Any
  metrics_event("llm.request.completed", session_key, request_id, {
    "duration_ms"       => JSON::Any.new(1200_i64),
    "ttft_ms"           => JSON::Any.new(ttft),
    "generation_ms"     => JSON::Any.new(800.0),
    "tokens_per_second" => JSON::Any.new(rate),
    "cache_hit_rate"    => JSON::Any.new(0.5),
    "usage"             => JSON::Any.new({
      "input_tokens"        => JSON::Any.new(input),
      "output_tokens"       => JSON::Any.new(output),
      "cached_input_tokens" => JSON::Any.new(input / 2),
      "total_input_tokens"  => JSON::Any.new(input),
    } of String => JSON::Any),
  })
end

module Sebas
  describe "LLM 指标注册表（M7.5-WP3 #453，契约 §8.3）" do
    it "活跃请求 → 完成事件的快照序列" do
      registry = Admin::IPC::MetricsRegistry.new
      key = "agent:main:local:tui:operator"

      registry.apply("llm.request.started", metrics_event("llm.request.started", key, "turn:a:r1:1", {
        "provider"      => JSON::Any.new("fake"),
        "message_count" => JSON::Any.new(3_i64),
        "started_at"    => JSON::Any.new("2026-12-08T06:00:00Z"),
      }))
      active = registry.snapshot(key)
      active["active"].as_bool.should be_true
      active["last_request_id"].as_s.should eq("turn:a:r1:1")
      active["request"]["state"].as_s.should eq("active")
      active["request"]["provider"].as_s.should eq("fake")
      active["request"]["message_count"].as_i.should eq(3)

      registry.apply("llm.request.progress", metrics_event("llm.request.progress", key, "turn:a:r1:1", {
        "elapsed_ms"                  => JSON::Any.new(420_i64),
        "estimated_output_tokens"     => JSON::Any.new(12_i64),
        "estimated_tokens_per_second" => JSON::Any.new(28.5),
      }))
      progressed = registry.snapshot(key)
      progressed["request"]["elapsed_ms"].as_i.should eq(420)
      progressed["request"]["estimated_tokens_per_second"].as_f.should eq(28.5)

      registry.apply("llm.request.completed", metrics_completed(key, "turn:a:r1:1", 380.0, 42.0, 12_400_i64, 34_i64))
      done = registry.snapshot(key)
      done["active"].as_bool.should be_false
      done["request"]["state"].as_s.should eq("completed")
      done["request"]["ttft_ms"].as_f.should eq(380.0)
      done["request"]["input_tokens"].as_i.should eq(12_400)
      done["recent_5"]["samples"].as_i.should eq(1)
      done["recent_5"]["ttft_ms"].as_f.should eq(380.0)
      done["server_time"].as_s.empty?.should be_false
    end

    it "迟到的进度事件不会覆盖新请求" do
      registry = Admin::IPC::MetricsRegistry.new
      key = "agent:main:local:tui:late"

      registry.apply("llm.request.started", metrics_event("llm.request.started", key, "turn:b:r1:1"))
      registry.apply("llm.request.started", metrics_event("llm.request.started", key, "turn:b:r2:2"))
      registry.apply("llm.request.progress", metrics_event("llm.request.progress", key, "turn:b:r1:1", {
        "elapsed_ms" => JSON::Any.new(9_999_i64),
      }))
      snapshot = registry.snapshot(key)
      snapshot["request"]["request_id"].as_s.should eq("turn:b:r2:2")
      snapshot["request"]["elapsed_ms"].raw.should be_nil
    end

    it "失败请求不进最近 5 次均值，未知会话返回空快照" do
      registry = Admin::IPC::MetricsRegistry.new
      key = "agent:main:local:tui:fail"
      registry.apply("llm.request.started", metrics_event("llm.request.started", key, "turn:c:r1:1"))
      registry.apply("llm.request.failed", metrics_event("llm.request.failed", key, "turn:c:r1:1", {
        "error_code" => JSON::Any.new("stream_timeout"),
      }))
      failed = registry.snapshot(key)
      failed["request"]["state"].as_s.should eq("failed")
      failed["request"]["error_code"].as_s.should eq("stream_timeout")
      failed["recent_5"]["samples"].as_i.should eq(0)

      empty = registry.snapshot("agent:other:local:tui:nobody")
      empty["active"].as_bool.should be_false
      empty["request"].raw.should be_nil
      empty["last_request_id"].raw.should be_nil
    end

    it "最近 5 次全保留并给出均值与有效数量" do
      registry = Admin::IPC::MetricsRegistry.new
      key = "agent:main:local:tui:recent"
      6.times do |index|
        registry.apply("llm.request.completed", metrics_completed(
          key, "turn:d:r#{index}:1", 100.0 + index, 10.0 + index, 1000_i64 + index, 10_i64
        ))
      end
      snapshot = registry.snapshot(key)
      snapshot["recent_5"]["samples"].as_i.should eq(5)
      # 只留最后 5 次（index 1..5）：ttft 均值 = 103.0
      snapshot["recent_5"]["ttft_ms"].as_f.should eq(103.0)
      snapshot["recent_5"]["effective"]["ttft_ms"].as_i.should eq(5)
    end

    it "会话数有界（超上限淘汰最久未更新）" do
      registry = Admin::IPC::MetricsRegistry.new
      registry.sessions_count.should eq(0)
      (Admin::IPC::MetricsRegistry::MAX_SESSIONS + 3).times do |index|
        registry.apply("llm.request.started", metrics_event(
          "llm.request.started", "agent:bulk#{index}:local:tui:operator", "turn:e#{index}:r1:1"
        ))
      end
      registry.sessions_count.should eq(Admin::IPC::MetricsRegistry::MAX_SESSIONS)
      registry.snapshot("agent:bulk0:local:tui:operator")["request"].raw.should be_nil
      registry.snapshot("agent:bulk#{(Admin::IPC::MetricsRegistry::MAX_SESSIONS + 2)}:local:tui:operator")["request"].raw.should_not be_nil
    end
  end
end

module Sebas
  describe "IPC 指标事件与快照命令（M7.5-WP3 #453，契约 §8.1/§8.3）" do
    it "只给声明 llm.metrics 的订阅者推送指标事件" do
      store = metrics_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-metrics-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        # 订阅了事件流但未声明 llm.metrics：不应收到指标事件。
        plain = TCPSocket.new("127.0.0.1", server.port)
        plain.sync = true
        plain.read_timeout = 5.seconds
        plain.puts(Admin::IPC::Hello.new(Admin::IPC::PROTOCOL, Admin::IPC::VERSION,
          ["events.subscribe"], server.token).to_frame)
        plain.gets.should_not be_nil # hello_ack
        plain.puts(%({"type":"events.subscribe","id":"s1"}))
        plain.gets.should_not be_nil # subscribe_ack

        opted = TCPSocket.new("127.0.0.1", server.port)
        opted.sync = true
        opted.read_timeout = 5.seconds
        opted.puts(Admin::IPC::Hello.new(Admin::IPC::PROTOCOL, Admin::IPC::VERSION,
          ["events.subscribe", "llm.metrics"], server.token).to_frame)
        opted.gets.should_not be_nil
        opted.puts(%({"type":"events.subscribe","id":"s2"}))
        opted.gets.should_not be_nil

        deadline = Time.instant + 5.seconds
        until server.tap.subscriber_count == 2 || Time.instant > deadline
          sleep 10.milliseconds
        end
        server.tap.subscriber_count.should eq(2)

        server.ingest_llm_metrics("llm.request.started",
          metrics_event("llm.request.started", "agent:main:local:tui:cap", "turn:cap:r1:1"))

        line = opted.gets.should_not be_nil
        frame = JSON.parse(line)
        frame["type"].as_s.should eq("event.llm.request.started")
        frame["payload"]["request_id"].as_s.should eq("turn:cap:r1:1")

        # 未声明的连接不应收到：给一个可读窗口，超时即证明没有事件（读超时抛 IO::TimeoutError）。
        plain.read_timeout = 200.milliseconds
        timed_out = begin
          plain.gets
          false
        rescue ::IO::TimeoutError
          true
        end
        timed_out.should be_true

        plain.close
        opted.close
      ensure
        server.close
        store.close
      end
    end

    it "重试与备用次数随完成事件进入快照（M7.5-WP5 #455）" do
      registry = ::Sebas::Admin::IPC::MetricsRegistry.new
      session = "agent:main:acc:email:counts@example.com"
      registry.apply("llm.request.started",
        metrics_event("llm.request.started", session, "req-counts"))
      registry.apply("llm.request.completed",
        metrics_event("llm.request.completed", session, "req-counts", {
          "ttft_ms"        => JSON::Any.new(120.0),
          "retry_count"    => JSON::Any.new(2_i64),
          "fallback_count" => JSON::Any.new(1_i64),
          "model"          => JSON::Any.new("fake/backup"),
        }))

      snapshot = registry.snapshot(session)
      snapshot["last_request_id"].as_s.should eq("req-counts")
      request = snapshot["request"].as_h
      request["retry_count"].as_i.should eq(2)
      request["fallback_count"].as_i.should eq(1)
      request["model"].as_s.should eq("fake/backup")
    end

    it "llm.metrics.snapshot 按会话返回当前与最近 5 次" do
      store = metrics_store
      data_dir = Path[Dir.tempdir, "sebas-ipc-metrics-spec", Random::Secure.hex(4)]
      server = Admin::IPC::Server.new(store, data_dir, port: 0) { {} of String => JSON::Any }
      server.listen
      begin
        client = Admin::TUI::Client.new(server.discovery_path)
        client.handshake.should_not be_nil
        key = "agent:main:local:tui:operator"

        server.metrics.apply("llm.request.started", metrics_event("llm.request.started", key, "turn:f:r1:1"))
        server.metrics.apply("llm.request.progress", metrics_event("llm.request.progress", key, "turn:f:r1:1", {
          "elapsed_ms"                  => JSON::Any.new(640_i64),
          "estimated_output_tokens"     => JSON::Any.new(48_i64),
          "estimated_tokens_per_second" => JSON::Any.new(75.0),
        }))

        frame = client.request("llm.metrics.snapshot", {"session_key" => JSON::Any.new(key)}).should_not be_nil
        payload = frame["payload"]
        payload["session_key"].as_s.should eq(key)
        payload["active"].as_bool.should be_true
        payload["last_request_id"].as_s.should eq("turn:f:r1:1")
        payload["request"]["state"].as_s.should eq("active")
        payload["request"]["elapsed_ms"].as_i.should eq(640)
        payload["server_time"].as_s.empty?.should be_false

        unknown = client.request("llm.metrics.snapshot", {"session_key" => JSON::Any.new("agent:ghost:local:tui:x")}).should_not be_nil
        unknown["payload"]["active"].as_bool.should be_false
        unknown["payload"]["request"].raw.should be_nil

        missing = client.request("llm.metrics.snapshot").should_not be_nil
        missing["error"].as_s.should contain("session_key")
        client.close
      ensure
        server.close
        store.close
      end
    end
  end
end
