require "json"
require "option_parser"
require "file_utils"
require "../../src/sessions/scheduling/admission_burst_harness"

# M6.6-WP3 持久 admission 突发基线独立执行入口（不接入生产 src/main.cr）。
# 退出码：0 = 正确性通过；1 = 正确性失败；2 = 参数或配置非法。

config_path : String? = nil
run_id : String = "admission-burst-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}"
output_json : String? = nil
events_jsonl_out : String? = nil
db_dir : String? = nil
max_pending_batches = 64_i64
max_pending_bytes = 1_048_576_i64
duplicate_probes = 5
expect_rejections = false

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: admission_burst_cli --config <run-config.json> [options]"
    parser.on("--config PATH", "Run config JSON path (required)") { |path| config_path = path }
    parser.on("--run-id ID", "Unique run identifier") { |val| run_id = val }
    parser.on("--output PATH", "Write raw harness report JSON to PATH (stdout if omitted)") { |path| output_json = path }
    parser.on("--events-out PATH", "Write per-event JSONL samples to PATH") { |path| events_jsonl_out = path }
    parser.on("--db-dir PATH", "Temporary SQLite database directory") { |path| db_dir = path }
    parser.on("--max-pending-batches N", "Per-session max_pending_batches limit") { |val| max_pending_batches = val.to_i64 }
    parser.on("--max-pending-bytes N", "Per-session max_pending_bytes limit") { |val| max_pending_bytes = val.to_i64 }
    parser.on("--duplicate-probes N", "Duplicate event_id probe count") { |val| duplicate_probes = val.to_i }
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

cfg_file = config_path
if cfg_file.nil? || !File.file?(cfg_file)
  STDERR.puts "usage error: --config is required and must point to an existing file"
  exit 2
end

begin
  raw = JSON.parse(File.read(cfg_file))
  cfg = Sebas::Sessions::Scheduling::BurstConfig.new(
    run_id: run_id,
    scenario_id: raw["scenario_id"].as_s,
    seed: raw["seed"].as_i64,
    sessions: raw["sessions"].as_i,
    active_sessions: raw["active_sessions"].as_i,
    burst_size: raw["burst_size"].as_i,
    message_bytes: raw["message_bytes"].as_i,
    injection_window_ms: raw["injection_window_ms"]?.try(&.as_i64?) || 0_i64,
    distribution: raw["distribution"].as_s,
    max_pending_batches: max_pending_batches,
    max_pending_bytes: max_pending_bytes,
    duplicate_probe_count: duplicate_probes,
    expect_capacity_rejections: expect_rejections
  )

  custom_db_dir = db_dir
  work_dir = custom_db_dir ? Path[custom_db_dir] : Path[Dir.tempdir, "sebas-admission-burst-cli", run_id]
  db_path = work_dir / "bench.db"
  harness = Sebas::Sessions::Scheduling::AdmissionBurstHarness.new
  result = harness.run(cfg, db_path)

  if ev_path = events_jsonl_out
    FileUtils.mkdir_p(File.dirname(ev_path))
    File.write(ev_path, result.events_jsonl)
  end

  json_str = "#{result.to_json}\n"
  if out_path = output_json
    FileUtils.mkdir_p(File.dirname(out_path))
    File.write(out_path, json_str)
  else
    puts json_str
  end

  FileUtils.rm_rf(work_dir) if custom_db_dir.nil?
  exit(result.correctness_passed ? 0 : 1)
rescue ex : JSON::ParseException | KeyError | TypeCastError | ArgumentError
  STDERR.puts "config error: #{ex.message}"
  exit 2
end
