require "file_utils"
require "json"
require "log"
require "option_parser"
require "./fork_join_harness"

# 日志定向至 STDERR，保证省略 --output 时 STDOUT 仅输出纯净合法 JSON
::Log.setup(:warn, ::Log::IOBackend.new(STDERR))

# M6.6-WP7 fork/join 快照、执行与汇聚基线独立执行入口（不接入生产 src/main.cr）。
# 退出码：0 = 全用例正确性通过；1 = 正确性或运行期失败；2 = 参数或配置非法。

config_path : String? = nil
run_id = "fork-join-#{Time.utc.to_s("%Y%m%dT%H%M%SZ")}"
output_json : String? = nil
events_jsonl_out : String? = nil
members_arg : String? = nil
outcomes_arg : String? = nil
parent_lines_opt : Int32? = nil
snapshot_window_opt : Int32? = nil
max_concurrent_opt : Int32? = nil
provider_delay_ms = 0_i64
rounds_per_case = 2

begin
  OptionParser.parse do |parser|
    parser.banner = "Usage: fork_join_cli --config <run-config.json> [options]"
    parser.on("--config PATH", "Run config JSON path (required; kind fork_join)") { |path| config_path = path }
    parser.on("--run-id ID", "Unique run identifier (safe charset only)") { |val| run_id = val }
    parser.on("--output PATH", "Write raw fork/join report JSON to PATH (stdout if omitted)") { |path| output_json = path }
    parser.on("--events-out PATH", "Write per-case JSONL samples to PATH") { |path| events_jsonl_out = path }
    parser.on("--members LIST", "Comma-separated member counts (default: 1,3,8,16)") { |val| members_arg = val }
    parser.on("--outcomes LIST", "Comma-separated outcome paths: success,failure,partial,timeout") { |val| outcomes_arg = val }
    parser.on("--parent-lines N", "Parent session transcript history lines (default: 40)") { |val| parent_lines_opt = val.to_i }
    parser.on("--snapshot-window N", "SnapshotBuilder window lines (default: 50)") { |val| snapshot_window_opt = val.to_i }
    parser.on("--max-concurrent N", "Override Fork::Executor max_concurrent") { |val| max_concurrent_opt = val.to_i }
    parser.on("--provider-delay-ms N", "FakeProvider fixed delay per member in ms (default: 0)") { |val| provider_delay_ms = val.to_i64 }
    parser.on("--rounds N", "Rounds per (member_count, outcome_path) case (default: 2)") { |val| rounds_per_case = val.to_i }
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

def resolve_fj_i32(val : Int32?, fallback : Int32) : Int32
  val.nil? ? fallback : val
end

fj_cfg = begin
  raw = JSON.parse(File.read(cfg_file))
  unless raw["kind"].as_s == "fork_join"
    raise ArgumentError.new("unsupported kind=#{raw["kind"].as_s} (expected fork_join)")
  end
  unless raw["workload_mode"].as_s == "open_loop"
    raise ArgumentError.new("unsupported workload_mode=#{raw["workload_mode"].as_s} (expected open_loop)")
  end

  parsed_members = if raw_m = members_arg
                     raw_m.split(",").map(&.strip.to_i)
                   else
                     Sebas::Bench::ForkJoin::DEFAULT_MEMBER_COUNTS.dup
                   end
  parsed_outcomes = if raw_o = outcomes_arg
                      raw_o.split(",").map(&.strip)
                    else
                      Sebas::Bench::ForkJoin::OUTCOME_PATHS.dup
                    end

  cfg = Sebas::Bench::ForkJoin::ForkJoinConfig.new(
    run_id: run_id,
    scenario_id: raw["scenario_id"].as_s,
    seed: raw["seed"].as_i64,
    member_counts: parsed_members,
    outcome_paths: parsed_outcomes,
    parent_transcript_lines: resolve_fj_i32(parent_lines_opt, 40),
    snapshot_window: resolve_fj_i32(snapshot_window_opt, 50),
    max_concurrent: resolve_fj_i32(max_concurrent_opt, raw["execution_concurrency"].as_i),
    message_bytes: raw["message_bytes"].as_i,
    provider_delay_ms: provider_delay_ms,
    rounds_per_case: rounds_per_case
  )
  cfg.validate!
  cfg
rescue ex : JSON::ParseException | KeyError | TypeCastError | ArgumentError | File::Error
  STDERR.puts "config error: #{ex.message}"
  exit 2
end

# 注意：Crystal 的 exit 会跳过 ensure，因此块内返回退出码，end 之后再调用 exit
owned_temp = Path[Dir.tempdir, "sebas-fork-join-cli", "#{run_id}-#{Process.pid}-#{Random.rand(1_000_000)}"]
exit_code = begin
  Dir.mkdir_p(owned_temp)
  result = Sebas::Bench::ForkJoin::Harness.new.run(fj_cfg, owned_temp)
  sqlite_ver = begin
    probe = Sebas::Platform::Store::Store.new(owned_temp / "version-probe.db")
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
    File.write(ev_path, result.events_jsonl)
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
