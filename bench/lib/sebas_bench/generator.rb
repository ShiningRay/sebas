# frozen_string_literal: true
# encoding: UTF-8

require "fileutils"
require "json"
require "time"
require_relative "validator"

# 运行基准摘要生成器与逐事件样本保留管理器（M6.6-WP1，#351）。
# 契约：docs/design/proposals/runtime-benchmark.md §5。
#
# - 生成器自动校验产出结构，dirty 构建拒绝生成 baseline；
# - 逐事件 JSONL 样本只在固定基准机仓库外目录按 run 原子落盘，默认保留最近 5 轮，
#   严禁把逐事件样本写进 Git 仓库的 bench/results/ 目录。
module SebasBench
  module Generator
    class GenerationError < StandardError; end

    DEFAULT_KEEP_LAST = 5

    module_function

    # 按运行配置与采集的构建/环境元数据构造完整结果摘要（自动过 Validator 校验）。
    def build_result(run_id:, scenario:, build:, machine:, load:,
                     measurement: nil, summary: nil, contamination: nil,
                     failures: [], classification: nil, now: Time.now.utc)
      tree_state = build.is_a?(Hash) ? build["tree_state"] : nil
      resolved_cls = if classification.nil?
                       tree_state == "clean" ? "baseline" : "ad_hoc"
                     else
                       classification.to_s
                     end

      if tree_state == "dirty" && resolved_cls == "baseline"
        raise GenerationError, "dirty 构建禁止生成 baseline，只能标 ad_hoc"
      end

      meas = measurement || default_unmeasured_measurement
      sum = summary || default_unmeasured_summary
      if resolved_cls == "baseline" && sum["measured"] != true
        resolved_cls = "ad_hoc" if classification.nil?
      end

      contam = contamination || {
        "status" => "unmeasured",
        "reasons" => [],
        "notes" => nil,
      }

      doc = {
        "schema" => 1,
        "run_id" => run_id.to_s,
        "classification" => resolved_cls,
        "recorded_at" => now.utc.iso8601,
        "scenario" => scenario,
        "build" => build,
        "machine" => machine,
        "load" => load,
        "measurement" => meas,
        "summary" => sum,
        "contamination" => contam,
        "failures" => failures,
      }

      check = Validator.validate_result(doc)
      unless check.ok?
        raise GenerationError, "生成的结果摘要未通过 schema 校验：#{check.errors.join("; ")}"
      end

      doc
    end

    # 从 run-config JSON 推导 scenario 与 load 字段，消除配置与摘要漂移。
    def from_run_config(config, config_ref:)
      check = Validator.validate_run_config(config)
      unless check.ok?
        raise GenerationError, "运行配置非法：#{check.errors.join("; ")}"
      end

      scenario = {
        "id" => config["scenario_id"],
        "name" => config["name"],
        "kind" => config["kind"],
        "workload_mode" => config["workload_mode"],
        "config_ref" => config_ref.to_s,
        "description" => config["description"],
      }
      load = {
        "sessions" => config["sessions"],
        "active_sessions" => config["active_sessions"],
        "execution_concurrency" => config["execution_concurrency"],
        "arrival_rate_msg_per_sec" => config["arrival_rate_msg_per_sec"],
        "burst_size" => config["burst_size"],
        "message_bytes" => config["message_bytes"],
        "injection_window_ms" => config["injection_window_ms"],
        "distribution" => config["distribution"],
      }
      [scenario, load]
    end

    # 固定基准机逐事件样本与摘要按 run 目录原子落盘，并只保留最近 keep_last（默认 5）轮。
    # repo_root 存在时通过 realpath 禁止 artifacts_root 落在整个 Git 仓库目录（或经符号链接指向仓库）内。
    def write_run_artifacts(artifacts_root:, run_id:, summary_hash:, event_samples_jsonl: nil,
                            keep_last: DEFAULT_KEEP_LAST, repo_root: nil)
      raise GenerationError, "run_id 非法（禁含路径分隔符、冒号或 ..）" unless safe_run_id?(run_id)
      raise GenerationError, "keep_last 必须为正整数" unless keep_last.is_a?(Integer) && keep_last > 0

      root_resolved = resolve_realpath_for_guard(artifacts_root)
      if repo_root
        repo_resolved = resolve_realpath_for_guard(repo_root)
        if path_within?(root_resolved, repo_resolved)
          raise GenerationError, "逐事件样本目录禁止位于 Git 仓库目录内（#{root_resolved}）"
        end
      end

      check = Validator.validate_result(summary_hash)
      unless check.ok?
        raise GenerationError, "拒绝落盘非法摘要：#{check.errors.join("; ")}"
      end

      FileUtils.mkdir_p(root_resolved)
      run_dir = File.join(root_resolved, run_id)
      FileUtils.mkdir_p(run_dir)

      summary_path = File.join(run_dir, "summary.json")
      atomic_write(summary_path, "#{JSON.pretty_generate(summary_hash)}\n")

      samples_path = nil
      unless event_samples_jsonl.nil?
        samples_path = File.join(run_dir, "events.jsonl")
        atomic_write(samples_path, event_samples_jsonl)
      end

      pruned = prune_old_runs(root_resolved, keep_last: keep_last, preserve_run_id: run_id)
      {
        "run_dir" => run_dir,
        "summary_path" => summary_path,
        "samples_path" => samples_path,
        "pruned_runs" => pruned,
      }
    end

    # 只管理包含 summary.json 的真实 run 目录（绝不误删非 benchmark 子目录），
    # 按 summary.json 的 recorded_at（缺省回退文件 mtime）升序保留最近 keep_last 轮，
    # 且当前刚写入的 preserve_run_id 永不被裁剪（规避自定义 run_id 字典序靠前被当场误删）。
    def prune_old_runs(artifacts_root, keep_last: DEFAULT_KEEP_LAST, preserve_run_id: nil)
      run_entries = Dir.children(artifacts_root).filter_map do |name|
        next if name.start_with?(".")

        dir = File.join(artifacts_root, name)
        summary_file = File.join(dir, "summary.json")
        next unless File.directory?(dir) && File.file?(summary_file)

        [run_sort_key(summary_file, name), name]
      end
      return [] if run_entries.length <= keep_last

      sorted = run_entries.sort_by { |key, name| [key, name] }.map(&:last)
      if preserve_run_id && sorted.include?(preserve_run_id)
        sorted.delete(preserve_run_id)
        sorted << preserve_run_id
      end
      to_remove = sorted[0...(sorted.length - keep_last)]
      to_remove.each { |name| FileUtils.rm_rf(File.join(artifacts_root, name)) }
      to_remove
    end

    def run_sort_key(summary_file, _name)
      parsed = JSON.parse(File.read(summary_file, encoding: "UTF-8"))
      if parsed.is_a?(Hash) && parsed["recorded_at"].is_a?(String)
        return Time.iso8601(parsed["recorded_at"]).to_f
      end
      File.mtime(summary_file).to_f
    rescue StandardError
      File.mtime(summary_file).to_f
    end

    def resolve_realpath_for_guard(path)
      expanded = File.expand_path(path)
      return File.realpath(expanded) if File.exist?(expanded)

      # 对尚未创建的深层目录，找到最近已存在的祖先解析符号链接再拼回后缀
      tail = []
      cursor = expanded
      until File.exist?(cursor)
        parent = File.dirname(cursor)
        break if parent == cursor

        tail.unshift(File.basename(cursor))
        cursor = parent
      end
      base = File.exist?(cursor) ? File.realpath(cursor) : cursor
      tail.empty? ? base : File.join(base, *tail)
    end

    def atomic_write(target_path, content)
      FileUtils.mkdir_p(File.dirname(target_path))
      tmp_path = "#{target_path}.tmp.#{Process.pid}.#{rand(1_000_000)}"
      File.write(tmp_path, content, encoding: "UTF-8")
      File.rename(tmp_path, target_path)
    ensure
      File.delete(tmp_path) if tmp_path && File.exist?(tmp_path)
    end

    def default_unmeasured_measurement
      {
        "clock_domain" => "unmeasured",
        "cross_process_merged" => false,
        "sample_retention_policy" => "keep_last_5",
        "raw_samples_in_git" => false,
        "event_sample_count" => 0,
        "sampler_failures" => [],
      }
    end

    def default_unmeasured_summary
      {
        "measured" => false,
        "correctness_passed" => false,
        "admitted" => nil,
        "completed" => nil,
        "rejected" => nil,
        "errors" => nil,
        "drain_time_ms" => nil,
        "throughput_msg_per_sec" => nil,
        "latency_ms" => {
          "p50" => nil,
          "p95" => nil,
          "p99" => nil,
          "max" => nil,
        },
      }
    end

    def safe_run_id?(run_id)
      run_id.is_a?(String) && /\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z/.match?(run_id) && !run_id.include?("..")
    end

    def path_within?(candidate, base)
      c = candidate.tr("\\", "/").chomp("/")
      b = base.tr("\\", "/").chomp("/")
      if /mswin|mingw|cygwin/i.match?(RbConfig::CONFIG["host_os"].to_s)
        c = c.downcase
        b = b.downcase
      end
      c == b || c.start_with?("#{b}/")
    end
  end
end
