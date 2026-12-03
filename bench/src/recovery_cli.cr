require "file_utils"
require "json"
require "option_parser"
require "./recovery_harness"

# M6.6-WP5 崩溃恢复基线独立执行入口（不接入生产 src/main.cr）。
# 支持三阶段运行模式：
# - --phase seed-and-hold：构造可复现崩溃点，保持 SQLite WAL 活跃连接并打印 READY_TO_KILL，供外层真实 OS 强杀；
# - --phase recover：在全新重启进程内打开同一 SQLite WAL 库执行恢复、重派、排空与对账；
# - --phase simulated：进程内造数关库再重开恢复（供无强杀单测/快速核验）。
#
# 退出码：0 = 正确性通过；1 = 正确性失败；2 = 参数或配置非法。

config_path : String? = nil
phase = "simulated"
tier = "medium"
run_id = "recovery-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}"
work_dir_arg : String? = nil
output_json : String? = nil
events_jsonl_out : String? = nil
crash_kill_ms : Float64? = nil
provider_delay_ms = 0_i64
drain_timeout_ms = 60_000_i64

# 历史量档位覆写（未指定时按 tier 派生）
override_completed : Int32? = nil
override_queued : Int32? = nil
override_collecting : Int32? = nil
override_not_started : Int32? = nil
override_lost_cb : Int32? = nil
override_dispatched : Int32? = nil
override_tasks : Int32? = nil

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: recovery_cli --config <run-config.json> --phase <seed-and-hold|recover|simulated> [options]"
    parser.on("--config PATH", "Run config JSON path (required; kind recovery)") { |path| config_path = path }
    parser.on("--phase MODE", "seed-and-hold, recover, or simulated (default: simulated)") { |val| phase = val }
    parser.on("--tier NAME", "History scale tier: small, medium, large (default: medium)") { |val| tier = val }
    parser.on("--run-id ID", "Unique run identifier (safe charset only)") { |val| run_id = val }
    parser.on("--work-dir PATH", "Workspace directory holding bench.db/manifest.json/deliveries.jsonl (never rm_rf)") { |path| work_dir_arg = path }
    parser.on("--output PATH", "Write raw recovery report JSON to PATH (stdout if omitted)") { |path| output_json = path }
    parser.on("--events-out PATH", "Write per-event JSONL samples to PATH") { |path| events_jsonl_out = path }
    parser.on("--crash-kill-ms N", "Measured OS kill wait duration in ms (optional)") { |val| crash_kill_ms = val.to_f64 }
    parser.on("--provider-delay-ms N", "FakeProvider fixed delay in ms (default: 0)") { |val| provider_delay_ms = val.to_i64 }
    parser.on("--drain-timeout-ms N", "Drain timeout in ms (default: 60000)") { |val| drain_timeout_ms = val.to_i64 }
    parser.on("--completed-history N", "Override completed history batch count") { |val| override_completed = val.to_i }
    parser.on("--unfinished-queued N", "Override unfinished queued batch count") { |val| override_queued = val.to_i }
    parser.on("--unfinished-collecting N", "Override unfinished collecting batch count") { |val| override_collecting = val.to_i }
    parser.on("--running-not-started N", "Override running not-started batch count") { |val| override_not_started = val.to_i }
    parser.on("--running-lost-cb N", "Override running lost-callback batch count") { |val| override_lost_cb = val.to_i }
    parser.on("--running-dispatched N", "Override running dispatched batch count") { |val| override_dispatched = val.to_i }
    parser.on("--unfinished-tasks N", "Override unfinished interrupted task count") { |val| override_tasks = val.to_i }
    parser.on("-h", "--help", "Show help") do
      puts parser
      exit 0
    end
  end
rescue ex : OptionParser::Exception | ArgumentError
  STDERR.puts "usage error: #{ex.message}"
  exit 2
end

unless Sebas::Bench::Recovery.safe_run_id?(run_id)
  STDERR.puts "usage error: invalid --run-id (allowed: [A-Za-z0-9][A-Za-z0-9._-]{0,127}, no '..' or path separators)"
  exit 2
end

unless {"seed-and-hold", "recover", "simulated"}.includes?(phase)
  STDERR.puts "usage error: invalid --phase #{phase.inspect}"
  exit 2
end

cfg_file = config_path
if cfg_file.nil? || !File.file?(cfg_file)
  STDERR.puts "usage error: --config is required and must point to an existing file"
  exit 2
end

def resolve_int_opt(override : Int32?, fallback : Int32) : Int32
  override.nil? ? fallback : override
end

# 档位预设：不同未完成历史量用于比较恢复耗时随历史量的变化曲线
tier_defaults = case tier
                when "small"  then {20, 12, 3, 3, 2, 2, 10}
                when "medium" then {100, 60, 12, 12, 8, 8, 40}
                when "large"  then {300, 180, 36, 36, 24, 24, 120}
                else
                  STDERR.puts "usage error: unsupported --tier #{tier.inspect} (expected small, medium, large)"
                  exit 2
                end

begin
  raw = JSON.parse(File.read(cfg_file))
  unless raw["kind"].as_s == "recovery"
    raise ArgumentError.new("unsupported kind=#{raw["kind"].as_s} (expected recovery)")
  end
  unless raw["workload_mode"].as_s == "open_loop"
    raise ArgumentError.new("unsupported workload_mode=#{raw["workload_mode"].as_s} (expected open_loop)")
  end

  crash_mode = phase == "simulated" ? "simulated_reopen" : "real_process_kill"
  cfg = Sebas::Bench::Recovery::RecoveryConfig.new(
    run_id: run_id,
    scenario_id: raw["scenario_id"].as_s,
    tier: tier,
    seed: raw["seed"].as_i64,
    sessions: raw["sessions"].as_i,
    active_sessions: raw["active_sessions"].as_i,
    pool_max_concurrency: raw["execution_concurrency"].as_i,
    completed_history_batches: resolve_int_opt(override_completed, tier_defaults[0]),
    unfinished_queued_batches: resolve_int_opt(override_queued, tier_defaults[1]),
    unfinished_collecting_batches: resolve_int_opt(override_collecting, tier_defaults[2]),
    running_not_started_batches: resolve_int_opt(override_not_started, tier_defaults[3]),
    running_completed_lost_cb_batches: resolve_int_opt(override_lost_cb, tier_defaults[4]),
    running_started_dispatched_batches: resolve_int_opt(override_dispatched, tier_defaults[5]),
    unfinished_tasks: resolve_int_opt(override_tasks, tier_defaults[6]),
    message_bytes: raw["message_bytes"].as_i,
    provider_delay_ms: provider_delay_ms,
    crash_mode: crash_mode,
    drain_timeout_ms: drain_timeout_ms
  )
  cfg.validate!

  owned_temp : Path? = nil
  work_dir = if custom = work_dir_arg
               Path[custom]
             else
               if phase == "recover" || phase == "seed-and-hold"
                 raise ArgumentError.new("--work-dir is required for --phase #{phase}")
               end
               tmp = Path[Dir.tempdir, "sebas-recovery-cli", "#{run_id}-#{Process.pid}-#{Random.rand(1_000_000)}"]
               owned_temp = tmp
               tmp
             end

  harness = Sebas::Bench::Recovery::Harness.new
  begin
    if phase == "seed-and-hold"
      _manifest, held_store = harness.seed_crash_state(cfg, work_dir, hold_open: true)
      puts "READY_TO_KILL"
      STDOUT.flush
      sleep 60.seconds
      held_store.try(&.close)
      exit 0
    end

    result = if phase == "recover"
               harness.run_recovery_phase(cfg, work_dir, crash_kill_ms)
             else
               harness.run_simulated_reopen(cfg, work_dir)
             end

    sqlite_ver = begin
      probe = Sebas::Platform::Store::Store.new(work_dir / "bench.db")
      begin
        probe.db.query_one("SELECT sqlite_version()", as: String)
      ensure
        probe.close
      end
    end

    if ev_path = events_jsonl_out
      FileUtils.mkdir_p(File.dirname(ev_path))
      File.write(ev_path, result.events_jsonl)
    end

    raw_doc = JSON.parse(result.to_json).as_h
    raw_doc["sqlite_version"] = JSON::Any.new(sqlite_ver)
    json_str = "#{raw_doc.to_json}\n"

    if out_path = output_json
      FileUtils.mkdir_p(File.dirname(out_path))
      File.write(out_path, json_str)
    else
      puts json_str
    end

    exit(result.correctness_passed ? 0 : 1)
  ensure
    FileUtils.rm_rf(owned_temp) if owned_temp && Dir.exists?(owned_temp)
  end
rescue ex : JSON::ParseException | KeyError | TypeCastError | ArgumentError | File::Error
  STDERR.puts "config error: #{ex.message}"
  exit 2
end
