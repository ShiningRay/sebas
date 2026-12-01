require "json"
require "file_utils"
require "./manifest"
require "./protocol"
require "./runner"

# 插件分解性能测量（演进 P2，#26；plugin-evolution.md §3.2）：
#
# 在决定是否评估 P3 常驻 worker 前，实测五段分解耗时：
#   1. 宿主机组装与闭包（compose_ms）
#   2. 进程创建与请求发送（spawn_ms）
#   3. 解释器冷启动 + 脚本解析 + 依赖加载（startup_and_load_ms，并通过空壳基线
#      拆出「纯进程启动基线」与「脚本解析及依赖加载增量」）
#   4. handler 业务执行（handler_ms）
#   5. capability host-call RTT（capability_rtt_ms）与进程收尾（teardown_ms）
#
# 不能只凭插件文件数量推断性能瓶颈——本模块输出可复现的 JSON 测量报告。
module Sebas
  module Plugins
    class PluginBenchmark
      record StageStats,
        mean_ms : Float64,
        p50_ms : Float64,
        p95_ms : Float64,
        min_ms : Float64,
        max_ms : Float64 do
        include JSON::Serializable
      end

      record StageShares,
        compose_pct : Float64,
        spawn_pct : Float64,
        baseline_startup_pct : Float64,
        script_and_lib_load_pct : Float64,
        handler_pct : Float64,
        capability_rtt_pct : Float64,
        teardown_pct : Float64 do
        include JSON::Serializable
      end

      record BenchmarkReport,
        plugin_id : String,
        version : String,
        action : String,
        iterations : Int32,
        warmup : Int32,
        succeeded : Int32,
        failed : Int32,
        lib_file_count : Int32,
        program_bytes : Int32,
        capability_calls_per_run : Float64,
        compose : StageStats,
        spawn : StageStats,
        startup_and_load : StageStats,
        baseline_startup : StageStats,
        script_and_lib_load_delta_ms : Float64,
        handler : StageStats,
        capability_rtt : StageStats,
        teardown : StageStats,
        total : StageStats,
        shares : StageShares do
        include JSON::Serializable
      end

      getter runner : Runner

      def initialize(@runner : Runner)
      end

      def measure(plugin : LoadedPlugin, action : String,
                  payload : JSON::Any = JSON::Any.new({} of String => JSON::Any),
                  config : JSON::Any = JSON::Any.new({} of String => JSON::Any),
                  iterations : Int32 = 5,
                  warmup : Int32 = 1) : BenchmarkReport
        raise ArgumentError.new("iterations must be positive") unless iterations > 0
        raise ArgumentError.new("warmup must be >= 0") unless warmup >= 0

        warmup.times { invoke(plugin, action, payload, config) }

        samples = [] of CallMetrics
        succeeded = 0
        failed = 0
        iterations.times do
          outcome = invoke(plugin, action, payload, config)
          if outcome.ok
            succeeded += 1
          else
            failed += 1
          end
          if m = outcome.metrics
            samples << m
          end
        end

        baseline_samples = measure_baseline(iterations, warmup)

        compose_stats = summarize(samples.map(&.compose_ms))
        spawn_stats = summarize(samples.map(&.spawn_ms))
        startup_stats = summarize(samples.map(&.startup_and_load_ms))
        baseline_stats = summarize(baseline_samples.map(&.startup_and_load_ms))
        handler_stats = summarize(samples.map(&.handler_ms))
        cap_stats = summarize(samples.map(&.capability_rtt_ms))
        teardown_stats = summarize(samples.map(&.teardown_ms))
        total_stats = summarize(samples.map(&.total_ms))

        delta = {startup_stats.mean_ms - baseline_stats.mean_ms, 0.0}.max.round(3)
        base_startup_part = Math.min(baseline_stats.mean_ms, startup_stats.mean_ms)
        total_mean = total_stats.mean_ms
        shares = StageShares.new(
          compose_pct: pct(compose_stats.mean_ms, total_mean),
          spawn_pct: pct(spawn_stats.mean_ms, total_mean),
          baseline_startup_pct: pct(base_startup_part, total_mean),
          script_and_lib_load_pct: pct(delta, total_mean),
          handler_pct: pct(handler_stats.mean_ms, total_mean),
          capability_rtt_pct: pct(cap_stats.mean_ms, total_mean),
          teardown_pct: pct(teardown_stats.mean_ms, total_mean),
        )

        lib_count = samples.first?.try(&.lib_file_count) || 0
        prog_bytes = samples.first?.try(&.program_bytes) || 0
        avg_caps = samples.empty? ? 0.0 : (samples.sum(&.capability_calls).to_f / samples.size).round(2)

        BenchmarkReport.new(
          plugin_id: plugin.id,
          version: plugin.manifest.version,
          action: action,
          iterations: iterations,
          warmup: warmup,
          succeeded: succeeded,
          failed: failed,
          lib_file_count: lib_count,
          program_bytes: prog_bytes,
          capability_calls_per_run: avg_caps,
          compose: compose_stats,
          spawn: spawn_stats,
          startup_and_load: startup_stats,
          baseline_startup: baseline_stats,
          script_and_lib_load_delta_ms: delta,
          handler: handler_stats,
          capability_rtt: cap_stats,
          teardown: teardown_stats,
          total: total_stats,
          shares: shares,
        )
      end

      # 空壳探针基线：与待测插件共用同一解释器，零 lib 文件、noop handler，
      # 用于从 startup_and_load_ms 中剥离纯进程冷启动 + prelude 解析底噪。
      private def measure_baseline(iterations : Int32, warmup : Int32) : Array(CallMetrics)
        tmp = Path[Dir.tempdir] / "sebas-bench-probe-#{Random::Secure.hex(6)}"
        FileUtils.mkdir_p(tmp)
        manifest_json = {
          schema_version: 1,
          id:             "bench-probe",
          version:        "1.0.0",
          api_version:    "1",
          entrypoint:     "plugin.rb",
          actions:        ["noop"],
        }.to_json
        File.write(tmp / "manifest.json", manifest_json, encoding: "UTF-8")
        File.write(tmp / "plugin.rb", "on_action(\"noop\") { |_p| nil }\n", encoding: "UTF-8")
        probe = LoadedPlugin.new(tmp, Manifest.parse(manifest_json))
        empty = JSON::Any.new({} of String => JSON::Any)
        warmup.times { invoke(probe, "noop", empty, empty) }
        out = [] of CallMetrics
        iterations.times do
          outcome = invoke(probe, "noop", empty, empty)
          unless outcome.ok
            raise RunnerError.new("benchmark baseline probe failed (#{outcome.error_code}): #{outcome.error_message}")
          end
          if m = outcome.metrics
            out << m
          end
        end
        out
      ensure
        FileUtils.rm_rf(tmp) if tmp && Dir.exists?(tmp)
      end

      private def invoke(plugin : LoadedPlugin, action : String,
                         payload : JSON::Any, config : JSON::Any) : CallOutcome
        request = Protocol::Request.new(
          request_id: "bench-#{Random::Secure.hex(6)}",
          plugin_id: plugin.id,
          action: action,
          context: JSON::Any.new({"benchmark" => JSON::Any.new(true)}),
          payload: payload,
          config: config,
          idempotency_key: nil,
        )
        @runner.call(plugin, request)
      end

      private def summarize(values : Array(Float64)) : StageStats
        return StageStats.new(0.0, 0.0, 0.0, 0.0, 0.0) if values.empty?
        sorted = values.sort
        mean = (sorted.sum / sorted.size).round(3)
        StageStats.new(
          mean_ms: mean,
          p50_ms: percentile(sorted, 0.50).round(3),
          p95_ms: percentile(sorted, 0.95).round(3),
          min_ms: sorted.first.round(3),
          max_ms: sorted.last.round(3),
        )
      end

      private def percentile(sorted : Array(Float64), q : Float64) : Float64
        return sorted.first if sorted.size == 1
        idx = ((sorted.size - 1) * q).ceil.to_i
        sorted[Math.min(idx, sorted.size - 1)]
      end

      private def pct(part : Float64, total : Float64) : Float64
        return 0.0 if total <= 0.0
        ((part / total) * 100.0).round(1)
      end
    end
  end
end
