# frozen_string_literal: true
# encoding: UTF-8

require "digest"
require "etc"
require "open3"
require "rbconfig"
require "time"

# 运行基准构建事实与匿名环境元数据采集器（M6.6-WP1，#351）。
# 契约：docs/design/proposals/runtime-benchmark.md §5.1–§5.2。
#
# 安全与隐私硬约束：
# - 首批不采温度或电源（disallowed_probes_excluded 显式标 false）；
# - 后台负载只采集白名单系统级匿名指标（loadavg / cpu_busy_pct / memory_used_pct），
#   绝不采集完整进程命令行、凭据、token 或真实消息；
# - 采样缺失一律写 nil 并在 missing_fields 给出原因，绝不伪造 0。
module SebasBench
  module Metadata
    CommandResult = Data.define(:stdout, :stderr, :success)

    DEFAULT_RUNNER = lambda do |argv, chdir:|
      out, err, status = Open3.capture3(*argv, chdir: chdir)
      CommandResult.new(out.encode("UTF-8", invalid: :replace, undef: :replace),
                        err.encode("UTF-8", invalid: :replace, undef: :replace),
                        status.success?)
    rescue Errno::ENOENT, Errno::EACCES, SystemCallError => e
      CommandResult.new("", e.message, false)
    end

    module_function

    # 采集构建事实：完整 40 位 commit、clean/dirty、构建参数、Crystal/SQLite 版本、
    # 二进制与 shard.lock 的 SHA-256 摘要。
    def collect_build(repo_root:, build_flags: [], binary_path: nil,
                      lockfile_path: nil, runner: DEFAULT_RUNNER)
      commit_res = runner.call(["git", "rev-parse", "HEAD"], chdir: repo_root)
      git_commit = commit_res.success ? commit_res.stdout.strip.downcase : "unknown"

      status_res = runner.call(["git", "status", "--porcelain"], chdir: repo_root)
      tree_state = if !status_res.success
                     "unknown"
                   elsif status_res.stdout.strip.empty?
                     "clean"
                   else
                     "dirty"
                   end

      crystal_res = runner.call(["crystal", "--version"], chdir: repo_root)
      crystal_version = if crystal_res.success
                          crystal_res.stdout.lines.first.to_s.strip
                        else
                          "unknown"
                        end
      crystal_version = "unknown" if crystal_version.empty?

      sqlite_version = detect_sqlite_version(repo_root: repo_root, runner: runner)

      lock_path = lockfile_path || File.join(repo_root, "shard.lock")
      lockfile_sha256 = sha256_file(lock_path) || "unknown"

      bin_sha256 = nil
      bin_missing_reason = nil
      if binary_path.nil? || binary_path.to_s.strip.empty?
        bin_missing_reason = "binary_path not provided (ad-hoc/schema generation)"
      elsif !File.file?(binary_path)
        bin_missing_reason = "binary not found at specified path"
      else
        bin_sha256 = sha256_file(binary_path)
        bin_missing_reason = "failed to hash binary" if bin_sha256.nil?
      end

      result = {
        "git_commit" => git_commit,
        "tree_state" => tree_state,
        "build_flags" => Array(build_flags).map(&:to_s),
        "crystal_version" => crystal_version,
        "sqlite_version" => sqlite_version,
        "binary_sha256" => bin_sha256,
        "lockfile_sha256" => lockfile_sha256,
      }
      result["binary_sha256_missing_reason"] = bin_missing_reason unless bin_missing_reason.nil?
      result
    end

    # 采集机器事实与白名单匿名后台负载（无进程命令行、无温度、无电源）。
    def collect_machine(host_alias: "local-bench-host", runtime_mode: "ad_hoc",
                        filesystem: nil, cpu_model: nil, memory_total_bytes: nil,
                        background_load: nil, os_info: nil, runner: DEFAULT_RUNNER,
                        repo_root: Dir.pwd)
      info = os_info || detect_os_info(runner: runner, repo_root: repo_root)
      missing = {}

      cores = info[:logical_cores]
      if cores.nil?
        cores = begin
          Etc.nprocessors
        rescue StandardError
          nil
        end
      end
      missing["logical_cores"] = "unable to detect logical CPU count" if cores.nil?

      resolved_cpu = cpu_model || info[:cpu_model]
      missing["cpu_model"] = "cpu_model unavailable in current probe" if resolved_cpu.nil?

      resolved_mem = memory_total_bytes || info[:memory_total_bytes]
      missing["memory_total_bytes"] = "memory_total_bytes unavailable in current probe" if resolved_mem.nil?

      resolved_fs = filesystem || info[:filesystem]
      missing["filesystem"] = "filesystem type not probed" if resolved_fs.nil?

      bg = background_load || collect_background_load(os: info[:os], runner: runner, repo_root: repo_root)

      {
        "host_alias" => host_alias.to_s,
        "os" => info[:os].to_s,
        "kernel" => info[:kernel].to_s,
        "arch" => info[:arch].to_s,
        "cpu_model" => resolved_cpu,
        "logical_cores" => cores,
        "memory_total_bytes" => resolved_mem,
        "filesystem" => resolved_fs,
        "runtime_mode" => runtime_mode.to_s,
        "missing_fields" => missing,
        "background_load" => bg,
        "disallowed_probes_excluded" => {
          "temperature" => false,
          "power" => false,
        },
      }
    end

    # 白名单系统级匿名后台负载采集（不枚举进程、不采命令行）。
    def collect_background_load(os:, runner: DEFAULT_RUNNER, repo_root: Dir.pwd)
      missing = {}
      load1 = nil
      load5 = nil
      load15 = nil
      cpu_busy = nil
      mem_used = nil

      if os.downcase.include?("linux") && File.readable?("/proc/loadavg")
        parts = File.read("/proc/loadavg", encoding: "UTF-8").strip.split
        if parts.length >= 3
          load1 = parts[0].to_f
          load5 = parts[1].to_f
          load15 = parts[2].to_f
        end
      elsif os.downcase.include?("darwin") || os.downcase.include?("macos")
        res = runner.call(["sysctl", "-n", "vm.loadavg"], chdir: repo_root)
        if res.success
          nums = res.stdout.scan(/\d+\.\d+/)
          if nums.length >= 3
            load1 = nums[0].to_f
            load5 = nums[1].to_f
            load15 = nums[2].to_f
          end
        end
      end

      if load1.nil?
        reason = "load average unavailable on #{os}"
        missing["load_avg_1m"] = reason
        missing["load_avg_5m"] = reason
        missing["load_avg_15m"] = reason
      end

      missing["cpu_busy_pct"] = "instantaneous CPU busy sampling not enabled in metadata-only probe" if cpu_busy.nil?
      missing["memory_used_pct"] = "memory usage sampling not enabled in metadata-only probe" if mem_used.nil?

      {
        "load_avg_1m" => load1,
        "load_avg_5m" => load5,
        "load_avg_15m" => load15,
        "cpu_busy_pct" => cpu_busy,
        "memory_used_pct" => mem_used,
        "sampling_window_ms" => 0,
        "missing_fields" => missing,
      }
    end

    def sha256_file(path)
      return nil if path.nil? || !File.file?(path)

      Digest::SHA256.file(path).hexdigest
    rescue SystemCallError
      nil
    end

    def detect_sqlite_version(repo_root:, runner:)
      res = runner.call(["sqlite3", "--version"], chdir: repo_root)
      if res.success
        first = res.stdout.strip.split.first
        return first unless first.nil? || first.empty?
      end
      "unknown"
    end

    def detect_os_info(runner:, repo_root:)
      host_os = RbConfig::CONFIG["host_os"].to_s
      host_cpu = RbConfig::CONFIG["host_cpu"].to_s
      os_name = case host_os
                when /mswin|mingw|cygwin/i then "windows"
                when /darwin/i then "macos"
                when /linux/i then "linux"
                else host_os.empty? ? "unknown" : host_os
                end
      kernel = detect_kernel(os_name, runner: runner, repo_root: repo_root)
      {
        os: os_name,
        kernel: kernel,
        arch: host_cpu.empty? ? "unknown" : host_cpu,
        cpu_model: nil,
        logical_cores: nil,
        memory_total_bytes: nil,
        filesystem: nil,
      }
    end

    def detect_kernel(os_name, runner:, repo_root:)
      return RUBY_PLATFORM if os_name == "windows"

      res = runner.call(["uname", "-sr"], chdir: repo_root)
      out = res.success ? res.stdout.strip : ""
      out.empty? ? RUBY_PLATFORM : out
    end
  end
end
