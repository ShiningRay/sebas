require "file_utils"
require "json"
require "option_parser"
require "./capacity_sweep"

# M6.6-WP6 1/10/50/100 会话容量扫描独立执行入口（不接入生产 src/main.cr）。
# 退出码：0 = 全档正确性通过；1 = 任一档正确性失败；2 = 参数或配置非法。

config_path : String? = nil
run_id = "capacity-sweep-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}"
output_json : String? = nil
events_jsonl_out : String? = nil
tiers_arg : String? = nil
per_session_rate_opt : Float64? = nil
duration_opt : Int64? = nil
warmup_opt : Int64? = nil
concurrency_opt : Int32? = nil
distribution_opt : String? = nil
provider_delay_ms = 0_i64
max_pending_batches = 64_i64
max_pending_bytes = 1_048_576_i64
rounds_per_tier = 2
max_anomaly_reruns = 1
drain_timeout_ms = 60_000_i64
expect_rejections = false

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: capacity_cli --config <run-config.json> [options]"
    parser.on("--config PATH", "Run config JSON path (required; kind capacity_sweep)") { |path| config_path = path }
    parser.on("--run-id ID", "Unique run identifier (safe charset only)") { |val| run_id = val }
    parser.on("--output PATH", "Write raw capacity sweep report JSON to PATH (stdout if omitted)") { |path| output_json = path }
    parser.on("--events-out PATH", "Write per-event JSONL samples to PATH") { |path| events_jsonl_out = path }
    parser.on("--tiers LIST", "Comma-separated session tiers (default: 1,10,50,100)") { |val| tiers_arg = val }
    parser.on("--per-session-rate N", "Per-session arrival rate in msg/s (default derived from config)") { |val| per_session_rate_opt = val.to_f64 }
    parser.on("--duration-seconds N", "Measurement window seconds per tier") { |val| duration_opt = val.to_i64 }
    parser.on("--warmup-seconds N", "Warmup seconds per tier") { |val| warmup_opt = val.to_i64 }
    parser.on("--execution-concurrency N", "Override Pool execution_concurrency") { |val| concurrency_opt = val.to_i }
    parser.on("--distribution NAME", "steady_rate or hot_session") { |val| distribution_opt = val }
    parser.on("--provider-delay-ms N", "FakeProvider fixed delay per turn in ms (default: 0 zero-delay control)") { |val| provider_delay_ms = val.to_i64 }
    parser.on("--max-pending-batches N", "Per-session max_pending_batches limit") { |val| max_pending_batches = val.to_i64 }
    parser.on("--max-pending-bytes N", "Per-session max_pending_bytes limit") { |val| max_pending_bytes = val.to_i64 }
    parser.on("--rounds N", "Rounds per tier (default: 2)") { |val| rounds_per_tier = val.to_i }
    parser.on("--max-anomaly-reruns N", "Max disclosed anomaly reruns per tier (default: 1)") { |val| max_anomaly_reruns = val.to_i }
    parser.on("--drain-timeout-ms N", "Drain timeout in ms (default: 60000)") { |val| drain_timeout_ms = val.to_i64 }
    parser.on("--expect-rejections", "Allow expected capacity rejections under tight limits") { expect_rejections = true }
    parser.on("-h", "--help", "Show help") do
      puts parser
      exit 0
    end
  end
rescue ex : OptionParser::Exception | ArgumentError
  STDERR.puts "usage error: #{ex.message}"
  exit 2
end

unless Sebas::Agents::E2EConfig.safe_run_id?(run_id)
  STDERR.puts "usage error: invalid --run-id (allowed: [A-Za-z0-9][A-Za-z0-9._-]{0,127}, no '..' or path separators)"
  exit 2
end

cfg_file = config_path
if cfg_file.nil? || !File.file?(cfg_file)
  STDERR.puts "usage error: --config is required and must point to an existing file"
  exit 2
end

def resolve_opt_f64(val : Float64?, fallback : Float64) : Float64
  val.nil? ? fallback : val
end

def resolve_opt_i64(val : Int64?, fallback : Int64) : Int64
  val.nil? ? fallback : val
end

def resolve_opt_i32(val : Int32?, fallback : Int32) : Int32
  val.nil? ? fallback : val
end

def resolve_opt_str(val : String?, fallback : String) : String
  val.nil? ? fallback : val
end

sweep_cfg = begin
  raw = JSON.parse(File.read(cfg_file))
  unless raw["kind"].as_s == "capacity_sweep"
    raise ArgumentError.new("unsupported kind=#{raw["kind"].as_s} (expected capacity_sweep)")
  end
  unless raw["workload_mode"].as_s == "open_loop"
    raise ArgumentError.new("unsupported workload_mode=#{raw["workload_mode"].as_s} (expected open_loop)")
  end

  parsed_tiers = if raw_tiers = tiers_arg
                   raw_tiers.split(",").map(&.strip.to_i)
                 else
                   Sebas::Bench::Capacity::DEFAULT_TIERS.dup
                 end

  cfg_sessions = raw["sessions"].as_i
  cfg_arrival = raw["arrival_rate_msg_per_sec"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) }
  raise ArgumentError.new("capacity_sweep config requires positive arrival_rate_msg_per_sec") unless cfg_arrival && cfg_arrival > 0.0
  cfg_duration = raw["duration_seconds"]?.try(&.as_i64?)
  raise ArgumentError.new("capacity_sweep config requires positive duration_seconds") unless cfg_duration && cfg_duration > 0
  cfg_warmup = raw["warmup_seconds"]?.try(&.as_i64?) || 0_i64

  default_per_session_rate = cfg_arrival / cfg_sessions.to_f64
  cfg = Sebas::Bench::Capacity::CapacitySweepConfig.new(
    run_id: run_id,
    scenario_id: raw["scenario_id"].as_s,
    seed: raw["seed"].as_i64,
    tier_sessions: parsed_tiers,
    per_session_rate_msg_per_sec: resolve_opt_f64(per_session_rate_opt, default_per_session_rate),
    duration_seconds: resolve_opt_i64(duration_opt, cfg_duration),
    warmup_seconds: resolve_opt_i64(warmup_opt, cfg_warmup),
    execution_concurrency: resolve_opt_i32(concurrency_opt, raw["execution_concurrency"].as_i),
    max_pending_batches: max_pending_batches,
    max_pending_bytes: max_pending_bytes,
    message_bytes: raw["message_bytes"].as_i,
    distribution: resolve_opt_str(distribution_opt, raw["distribution"].as_s),
    provider_delay_ms: provider_delay_ms,
    expect_capacity_rejections: expect_rejections,
    rounds_per_tier: rounds_per_tier,
    max_anomaly_reruns: max_anomaly_reruns,
    drain_timeout_ms: drain_timeout_ms
  )
  cfg.validate!
  cfg
rescue ex : JSON::ParseException | KeyError | TypeCastError | ArgumentError | File::Error
  STDERR.puts "config error: #{ex.message}"
  exit 2
end

owned_temp = Path[Dir.tempdir, "sebas-capacity-cli", "#{run_id}-#{Process.pid}-#{Random.rand(1_000_000)}"]
exit_code = begin
  Dir.mkdir_p(owned_temp)
  result = Sebas::Bench::Capacity::SweepHarness.new.run(sweep_cfg, owned_temp)
  sqlite_ver = begin
    probe_db = owned_temp / "version-probe.db"
    probe = Sebas::Platform::Store::Store.new(probe_db)
    begin
      probe.db.query_one("SELECT sqlite_version()", as: String)
    ensure
      probe.close
    end
  rescue
    nil
  end

  if ev_path = events_jsonl_out
    FileUtils.mkdir_p(File.dirname(ev_path))
    File.write(ev_path, result.event_samples_jsonl)
  end

  raw_doc = JSON.parse(result.to_json).as_h
  raw_doc["sqlite_version"] = JSON::Any.new(sqlite_ver) if sqlite_ver
  json_str = "#{raw_doc.to_json}\n"

  if out_path = output_json
    FileUtils.mkdir_p(File.dirname(out_path))
    File.write(out_path, json_str)
  else
    puts json_str
  end

  result.correctness_passed ? 0 : 1
rescue ex
  STDERR.puts "runtime error: #{ex.message}"
  1
ensure
  FileUtils.rm_rf(owned_temp) if Dir.exists?(owned_temp)
end
exit(exit_code)
