require "spec"
require "json"
require "file_utils"
require "http/client"
require "../../src/sebas"
require "../../src/admin/http/hook_observability"
require "../../src/platform/store/store"
require "../../src/admin/service/commands"

private def hook_desc(hook : String, mode : String = "hmac",
                      rps : Float64? = nil, burst : Int32? = nil) : ::Sebas::Admin::HTTP::HookDescriptor
  limit = rps && burst ? ::Sebas::Admin::HTTP::HookRateLimit.new(rps, burst) : nil
  ::Sebas::Admin::HTTP::HookDescriptor.new(hook, mode, limit)
end

describe ::Sebas::Admin::HTTP::HookMetrics do
  it "lists loaded hooks sorted with mode/rate_limit and zero-initialized counters; reads have no side effects" do
    metrics = ::Sebas::Admin::HTTP::HookMetrics.new
    metrics.configure([
      hook_desc("zeta", "hmac", 2.5, 3),
      hook_desc("alpha", "none"),
    ])
    payload = metrics.snapshot
    hooks = payload["hooks"].as_a
    hooks.map(&.["hook"].as_s).should eq(["alpha", "zeta"])
    alpha = hooks[0]
    alpha["mode"].as_s.should eq("none")
    alpha["rate_limit"].raw.should be_nil
    alpha["counters"].as_h.keys.sort!.should eq(::Sebas::Admin::HTTP::HookMetrics::COUNTER_KEYS.sort)
    alpha["counters"].as_h.values.sum(&.as_i64).should eq(0_i64)
    zeta = hooks[1]
    zeta["mode"].as_s.should eq("hmac")
    zeta["rate_limit"]["rps"].as_f.should eq(2.5)
    zeta["rate_limit"]["burst"].as_i64.should eq(3_i64)

    metrics.record_request("zeta")
    metrics.increment("zeta", "accepted")
    metrics.increment("zeta", "not_a_counter")
    metrics.record_request("unknown")
    metrics.increment("unknown", "accepted")
    metrics.snapshot["hooks"].as_a.size.should eq(2)

    zeta_after = metrics.snapshot["hooks"].as_a.find! { |entry| entry["hook"].as_s == "zeta" }
    zeta_after["counters"]["requests"].as_i64.should eq(1_i64)
    zeta_after["counters"]["accepted"].as_i64.should eq(1_i64)
    zeta_after["counters"]["auth_rejected"].as_i64.should eq(0_i64)
    metrics.snapshot["hooks"].as_a.find! { |entry| entry["hook"].as_s == "zeta" }["counters"]["requests"].as_i64.should eq(1_i64)
  end

  it "enforces non-blocking token buckets per hook, isolated, with refill recovery" do
    metrics = ::Sebas::Admin::HTTP::HookMetrics.new
    metrics.configure([
      hook_desc("limited-a", "hmac", 20.0, 2),
      hook_desc("limited-b", "hmac", 20.0, 2),
      hook_desc("legacy", "none"),
    ])
    metrics.allow?("limited-a").should be_true
    metrics.allow?("limited-a").should be_true
    start = Time.instant
    metrics.allow?("limited-a").should be_false
    (Time.instant - start).should be < 50.milliseconds

    metrics.allow?("limited-b").should be_true
    metrics.allow?("limited-b").should be_true
    metrics.allow?("limited-b").should be_false
    50.times { metrics.allow?("legacy").should be_true }
    metrics.allow?("unknown").should be_true

    sleep 110.milliseconds
    metrics.allow?("limited-a").should be_true
  end

  it "uses default 5 rps / 10 burst and custom limits on configure" do
    metrics = ::Sebas::Admin::HTTP::HookMetrics.new
    metrics.configure([hook_desc("default", "none", 5.0, 10)])
    10.times { metrics.allow?("default").should be_true }
    metrics.allow?("default").should be_false

    metrics.configure([hook_desc("default", "hmac", 50.0, 1)])
    metrics.allow?("default").should be_true
    metrics.allow?("default").should be_false
    sleep 50.milliseconds
    metrics.allow?("default").should be_true
  end

  it "rebuilds buckets on configure, preserves counters for retained hooks, drops removed and zeroes new" do
    metrics = ::Sebas::Admin::HTTP::HookMetrics.new
    metrics.configure([hook_desc("a", "hmac", 10.0, 1), hook_desc("b", "none")])
    3.times { metrics.record_request("a") }
    metrics.increment("a", "accepted")
    2.times { metrics.record_request("b") }
    metrics.allow?("a").should be_true
    metrics.allow?("a").should be_false

    metrics.configure([hook_desc("a", "hmac", 10.0, 1), hook_desc("c", "none")])
    hooks = metrics.snapshot["hooks"].as_a
    hooks.map(&.["hook"].as_s).should eq(["a", "c"])
    a = hooks[0]
    a["counters"]["requests"].as_i64.should eq(3_i64)
    a["counters"]["accepted"].as_i64.should eq(1_i64)
    hooks[1]["counters"]["requests"].as_i64.should eq(0_i64)
    metrics.allow?("a").should be_true
    metrics.allow?("a").should be_false
  end

  it "classifies loopback binds (127.0.0.0/8, ::1, localhost) versus exposed binds" do
    ["127.0.0.1", "127.42.7.9", "::1", "[::1]", "localhost", "LOCALHOST",
     "0:0:0:0:0:0:0:1"].each do |bind|
      ::Sebas::Admin::HTTP::HookMetrics.loopback_bind?(bind).should be_true, bind
    end
    ["0.0.0.0", "::", "192.168.1.20", "10.0.0.1", "127.0.0.256", "127.1",
     "example.com", "", "127.0.0.1:80"].each do |bind|
      ::Sebas::Admin::HTTP::HookMetrics.loopback_bind?(bind).should be_false, bind
    end
  end

  it "metrics.hooks is a registered GET command requiring auth and returns 503 when unwired" do
    ::Sebas::Admin::Service::Commands.known?("metrics.hooks").should be_true
    ::Sebas::Admin::Service::Commands.auth_required?("metrics.hooks").should be_true
    table = ::Sebas::Admin::Service::Commands::REGISTRY.route_table
    table["metrics.hooks"].should eq(["GET", "/api/v1/metrics.hooks"])

    dir = Path[Dir.tempdir, "sebas-metrics-hooks-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "store.db")
    begin
      commands = ::Sebas::Admin::Service::Commands.new(store, dir)
      unwired = commands.call("metrics.hooks", {} of String => JSON::Any)
      unwired.should_not be_nil
      unwired.try(&.status).should eq(503)
      unwired.try(&.error).to_s.should contain("metrics.hooks not wired")

      metrics = ::Sebas::Admin::HTTP::HookMetrics.new
      metrics.configure([hook_desc("github", "hmac", 5.0, 10)])
      commands.hook_metrics = metrics
      wired = commands.call("metrics.hooks", {} of String => JSON::Any)
      wired.should_not be_nil
      wired.try(&.status).should eq(200)
      wired.try(&.payload).try(&.["hooks"].as_a.size).should eq(1)
    ensure
      store.close
      FileUtils.rm_rf(dir)
    end
  end

  it "HTTP /api/v1/metrics.hooks enforces the token gate and returns 503 when unwired" do
    dir = Path[Dir.tempdir, "sebas-metrics-http-#{Random::Secure.hex(4)}"]
    FileUtils.mkdir_p(dir)
    store = ::Sebas::Platform::Store::Store.new(dir / "store.db")
    commands = ::Sebas::Admin::Service::Commands.new(store, dir)
    server = ::Sebas::Admin::HTTP::Server.new(
      ::Sebas::Channels::Registry.new,
      ::Sebas::Admin::IPC::EventTap.new,
      "127.0.0.1", 0, "token", "tok-admin") do
      {} of String => JSON::Any
    end
    server.commands = commands
    server.listen
    begin
      base = "http://127.0.0.1:#{server.port}/api/v1/metrics.hooks"
      HTTP::Client.get(base).status_code.should eq(401)
      auth = HTTP::Headers{"Authorization" => "Bearer tok-admin"}
      unwired = HTTP::Client.get(base, headers: auth)
      unwired.status_code.should eq(503)
      JSON.parse(unwired.body)["error"].as_s.should contain("metrics.hooks not wired")

      metrics = ::Sebas::Admin::HTTP::HookMetrics.new
      metrics.configure([hook_desc("github", "hmac", 5.0, 10)])
      commands.hook_metrics = metrics
      ok = HTTP::Client.get(base, headers: auth)
      ok.status_code.should eq(200)
      JSON.parse(ok.body)["hooks"].as_a.first["hook"].as_s.should eq("github")
    ensure
      server.close
      store.close
      FileUtils.rm_rf(dir)
    end
  end
end
