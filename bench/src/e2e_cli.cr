require "file_utils"
require "json"
require "option_parser"
require "../../src/agents/e2e_harness"

# M6.6-WP4 FakeProvider 端到端突发与持续低频基线独立执行入口（不接入生产 src/main.cr）。
# 退出码：0 = 正确性通过；1 = 正确性失败；2 = 参数或配置非法。

config_path : String? = nil
run_id : String = "e2e-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}"
output_json : String? = nil
events_jsonl_out : String? = nil
db_dir : String? = nil
provider_delay_ms = 0_i64
failure_every : Int32? = nil
duplicate_probes = 4
max_pending_batches = 64_i64
max_pending_bytes = 1_048_576_i64
session_queue_capacity = 16
drain_timeout_ms = 60_000_i64
expect_rejections = false

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: e2e_cli --config <run-config.json> [options]"
    parser.on("--config PATH", "Run config JSON path (required; kind e2e_burst or e2e_sustained)") { |path| config_path = path }
    parser.on("--run-id ID", "Unique run identifier (safe charset only)") { |val| run_id = val }
    parser.on("--output PATH", "Write raw harness report JSON to PATH (stdout if omitted)") { |path| output_json = path }
    parser.on("--events-out PATH", "Write per-event JSONL samples to PATH") { |path| events_jsonl_out = path }
    parser.on("--db-dir PATH", "Directory for SQLite database (never recursively deleted)") { |path| db_dir = path }
    parser.on("--provider-delay-ms N", "FakeProvider fixed delay per turn in ms (default: 0 zero-delay control)") { |val| provider_delay_ms = val.to_i64 }
    parser.on("--failure-every N", "FakeProvider controlled failure every N calls (optional)") { |val| failure_every = val.to_i }
    parser.on("--duplicate-probes N", "Duplicate event_id probe count (default: 4)") { |val| duplicate_probes = val.to_i }
    parser.on("--max-pending-batches N", "Per-session max_pending_batches limit") { |val| max_pending_batches = val.to_i64 }
    parser.on("--max-pending-bytes N", "Per-session max_pending_bytes limit") { |val| max_pending_bytes = val.to_i64 }
    parser.on("--session-queue-capacity N", "Pool per-session queue capacity (default: 16)") { |val| session_queue_capacity = val.to_i }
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

begin
  raw = JSON.parse(File.read(cfg_file))
  workload_mode = raw["workload_mode"].as_s
  unless workload_mode == "open_loop"
    raise ArgumentError.new("unsupported workload_mode=#{workload_mode} (e2e_cli only executes open_loop; §4.4 forbids mixing modes)")
  end

  kind = raw["kind"].as_s
  mode = case kind
         when "e2e_burst"     then "burst"
         when "e2e_sustained" then "sustained"
         else
           raise ArgumentError.new("unsupported kind=#{kind} (expected e2e_burst or e2e_sustained)")
         end

  burst_size = 1
  arrival_rate = 1.0
  duration_secs = 1_i64
  if mode == "burst"
    parsed_burst = raw["burst_size"]?.try(&.as_i?)
    raise ArgumentError.new("e2e_burst requires positive integer burst_size") unless parsed_burst && parsed_burst > 0
    burst_size = parsed_burst
  else
    parsed_rate = raw["arrival_rate_msg_per_sec"]?.try { |val| val.as_f? || val.as_i64?.try(&.to_f64) }
    parsed_dur = raw["duration_seconds"]?.try(&.as_i64?)
    raise ArgumentError.new("e2e_sustained requires positive arrival_rate_msg_per_sec") unless parsed_rate && parsed_rate > 0.0
    raise ArgumentError.new("e2e_sustained requires positive duration_seconds") unless parsed_dur && parsed_dur > 0
    arrival_rate = parsed_rate
    duration_secs = parsed_dur
  end

  warmup_secs = raw["warmup_seconds"]?.try(&.as_i64?) || 0_i64
  inject_window = raw["injection_window_ms"]?.try(&.as_i64?) || 0_i64

  cfg = Sebas::Agents::E2EConfig.new(
    run_id: run_id,
    scenario_id: raw["scenario_id"].as_s,
    mode: mode,
    seed: raw["seed"].as_i64,
    sessions: raw["sessions"].as_i,
    active_sessions: raw["active_sessions"].as_i,
    burst_size: burst_size,
    injection_window_ms: inject_window,
    sustained_rate_msg_per_sec: arrival_rate,
    duration_seconds: duration_secs,
    warmup_seconds: warmup_secs,
    distribution: raw["distribution"].as_s,
    message_bytes: raw["message_bytes"].as_i,
    pool_max_concurrency: raw["execution_concurrency"].as_i,
    pool_session_queue_capacity: session_queue_capacity,
    max_pending_batches: max_pending_batches,
    max_pending_bytes: max_pending_bytes,
    provider_delay_ms: provider_delay_ms,
    failure_every: failure_every,
    duplicate_probe_count: duplicate_probes,
    expect_capacity_rejections: expect_rejections,
    drain_timeout_ms: drain_timeout_ms
  )
  cfg.validate!

  # 仅对自建隔离临时目录做清理；外部 --db-dir 永不 rm_rf，只清理目标 SQLite 文件
  custom_db_dir = db_dir
  owned_temp_dir : Path? = nil
  work_dir = if custom_db_dir
               Path[custom_db_dir]
             else
               tmp = Path[Dir.tempdir, "sebas-e2e-cli", "#{run_id}-#{Process.pid}-#{Random.rand(1_000_000)}"]
               owned_temp_dir = tmp
               tmp
             end
  Dir.mkdir_p(work_dir)
  db_path = work_dir / "bench.db"
  [db_path.to_s, "#{db_path}-wal", "#{db_path}-shm"].each do |target|
    File.delete(target) if File.file?(target)
  end

  store = Sebas::Platform::Store::Store.new(db_path)
  sqlite_ver = store.db.query_one("SELECT sqlite_version()", as: String)
  result = begin
    Sebas::Agents::E2EHarness.new.run_with_store(cfg, store, db_path)
  ensure
    store.close
  end

  if ev_path = events_jsonl_out
    FileUtils.mkdir_p(File.dirname(ev_path))
    File.write(ev_path, result.events_jsonl)
  end

  # 在原始报告 JSON 顶层附带运行时链接的 SQLite 版本，供无 sqlite3 CLI 的宿主机回填构建事实
  raw_doc = JSON.parse(result.to_json).as_h
  raw_doc["sqlite_version"] = JSON::Any.new(sqlite_ver)
  json_str = "#{raw_doc.to_json}\n"

  if out_path = output_json
    FileUtils.mkdir_p(File.dirname(out_path))
    File.write(out_path, json_str)
  else
    puts json_str
  end

  FileUtils.rm_rf(owned_temp_dir) if owned_temp_dir
  exit(result.correctness_passed ? 0 : 1)
rescue ex : JSON::ParseException | KeyError | TypeCastError | ArgumentError
  STDERR.puts "config error: #{ex.message}"
  exit 2
end
