# frozen_string_literal: true
# encoding: UTF-8

require "json"
require "time"

# 运行基准结果摘要与运行配置验证器（M6.6-WP1，#351）。
#
# 验收口径（docs/design/proposals/runtime-benchmark.md §5 与 #351）：
# 1. 只检查结构、来源、正确性一致性、隐私边界与环境字段，绝不判断 p95 或吞吐数值门槛；
# 2. commit、tree 状态、构建参数、Crystal/SQLite 版本、二进制与 lockfile 摘要缺失即拒绝
#    （正式基线拒绝 "unknown" 退化值）；
# 3. dirty 构建只能标 ad_hoc，不能进入正式基线（baseline）；
# 4. 污染状态仅允许 not_observed / suspected / unmeasured，禁止 clean 布尔字段；
# 5. 采样缺失必须写 null 并附白名单 missing_fields 原因；
# 6. 拦截真实消息、凭据、token、本机绝对路径与完整进程命令行字段或形态。
module SebasBench
  module Validator
    ValidationResult = Data.define(:ok, :errors, :schema, :classification) do
      def ok?
        ok
      end

      def to_h
        {
          "ok" => ok,
          "schema" => schema,
          "classification" => classification,
          "errors" => errors,
        }
      end
    end

    REQUIRED_TOP_KEYS = %w[
      schema run_id classification recorded_at scenario build
      machine load measurement summary contamination failures
    ].freeze

    ALLOWED_CLASSIFICATIONS = %w[baseline ad_hoc].freeze
    ALLOWED_SCENARIO_KINDS = %w[
      admission_burst e2e_burst e2e_sustained recovery
      capacity_sweep fork_join example_placeholder
    ].freeze
    ALLOWED_WORKLOAD_MODES = %w[open_loop closed_loop].freeze
    ALLOWED_TREE_STATES = %w[clean dirty].freeze
    ALLOWED_CLOCK_DOMAINS = %w[monotonic_single_process cross_process_marked unmeasured].freeze
    ALLOWED_CONTAMINATION_STATUSES = %w[not_observed suspected unmeasured].freeze

    MACHINE_NULLABLE_FIELDS = %w[cpu_model logical_cores memory_total_bytes filesystem].freeze
    BG_NULLABLE_FIELDS = %w[
      load_avg_1m load_avg_5m load_avg_15m cpu_busy_pct memory_used_pct sampling_window_ms
    ].freeze

    HEX40 = /\A[0-9a-f]{40}\z/
    HEX64 = /\A[0-9a-f]{64}\z/
    RFC3339_STRICT = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})\z/
    WINDOWS_DRIVE = /\A[A-Za-z]:/

    # 禁存键名及其词段变体（非目标红线：不保存真实消息、凭据、token 或完整进程命令行）
    FORBIDDEN_KEYS = %w[
      cmdline command_line argv process_list processes
      password passwd api_key apikey token access_token refresh_token
      secret private_key authorization cookie raw_message message_body prompt
    ].freeze

    FORBIDDEN_KEY_PATTERN = /(?:^|_)(?:cmdline|command_line|argv|process_list|password|passwd|api_key|apikey|token|secret|private_key|authorization|cookie|raw_message|message_body|prompt)(?:$|_)/

    SECRET_VALUE_PATTERNS = [
      /\bBearer\s+[A-Za-z0-9._~+\/-]{8,}=*/i,
      /\bBasic\s+[A-Za-z0-9+\/]{8,}={0,2}(?=\s|$|["',;\}])/,
      /-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,
      /\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{20,}\b/,
      /\bsk-(?:live-|test-|proj-|ant-api\d*-)?[A-Za-z0-9]{20,}\b/,
    ].freeze

    module_function

    # mode: :auto（按摘要内 classification 校验）| :baseline（强制按正式基线严格校验）| :ad_hoc
    def validate_result(data, mode: :auto)
      errors = []
      unless data.is_a?(Hash)
        return ValidationResult.new(false, ["根对象必须为 JSON Object"], nil, nil)
      end

      validate_top_keys(data, errors)
      validate_schema_and_identity(data, mode, errors)
      validate_scenario(data["scenario"], errors)
      validate_build(data["build"], data["classification"], mode, errors)
      validate_machine(data["machine"], data["classification"], mode, errors)
      validate_load(data["load"], errors)
      validate_measurement(data["measurement"], errors)
      validate_summary(data["summary"], data["classification"], mode, data["failures"], data["measurement"], errors)
      validate_contamination(data["contamination"], errors)
      validate_failures(data["failures"], errors)
      scan_forbidden_privacy(data, "$", errors)

      ValidationResult.new(errors.empty?, errors, data["schema"], data["classification"])
    end

    def validate_result_file(path, mode: :auto)
      raw = File.read(path, encoding: "UTF-8")
      data = JSON.parse(raw)
      validate_result(data, mode: mode)
    rescue JSON::ParserError => e
      ValidationResult.new(false, ["JSON 解析失败：#{e.message}"], nil, nil)
    rescue SystemCallError => e
      ValidationResult.new(false, ["无法读取文件：#{e.message}"], nil, nil)
    end

    def validate_run_config(data)
      errors = []
      unless data.is_a?(Hash)
        return ValidationResult.new(false, ["运行配置根对象必须为 JSON Object"], nil, nil)
      end

      required = %w[
        schema scenario_id name kind workload_mode seed sessions
        active_sessions execution_concurrency message_bytes distribution retention_keep_last
      ]
      allowed = required + %w[burst_size arrival_rate_msg_per_sec injection_window_ms warmup_seconds duration_seconds description]

      required.each { |k| errors << "缺少必填字段 #{k}" unless data.key?(k) }
      (data.keys - allowed).each { |k| errors << "运行配置存在未声明字段 #{k}" }

      errors << "schema 必须为整数 1" unless data["schema"] == 1
      errors << "scenario_id 必须为非空字符串" unless non_empty_string?(data["scenario_id"])
      errors << "name 必须为非空字符串" unless non_empty_string?(data["name"])
      errors << "kind 非法（#{data["kind"].inspect}）" unless ALLOWED_SCENARIO_KINDS.include?(data["kind"])
      errors << "workload_mode 必须为 open_loop 或 closed_loop" unless ALLOWED_WORKLOAD_MODES.include?(data["workload_mode"])
      errors << "seed 必须为非负整数" unless non_neg_int?(data["seed"])
      errors << "sessions 必须为正整数" unless pos_int?(data["sessions"])
      errors << "active_sessions 必须为正整数" unless pos_int?(data["active_sessions"])
      if pos_int?(data["sessions"]) && pos_int?(data["active_sessions"]) && data["active_sessions"] > data["sessions"]
        errors << "active_sessions 不能大于 sessions"
      end
      errors << "execution_concurrency 必须为正整数" unless pos_int?(data["execution_concurrency"])
      errors << "message_bytes 必须为正整数" unless pos_int?(data["message_bytes"])
      errors << "distribution 必须为非空字符串" unless non_empty_string?(data["distribution"])
      errors << "retention_keep_last 必须为固定整数 5" unless data["retention_keep_last"] == 5

      # 补齐 Schema 中 6 个可选字段的类型/下界校验，消除 Schema 与 Validator 漂移
      if data.key?("burst_size") && !data["burst_size"].nil? && !pos_int?(data["burst_size"])
        errors << "burst_size 必须为正整数或 null"
      end
      if data.key?("arrival_rate_msg_per_sec") && !data["arrival_rate_msg_per_sec"].nil? &&
         !non_neg_number?(data["arrival_rate_msg_per_sec"])
        errors << "arrival_rate_msg_per_sec 必须为非负数或 null"
      end
      if data.key?("injection_window_ms") && !data["injection_window_ms"].nil? &&
         !non_neg_int?(data["injection_window_ms"])
        errors << "injection_window_ms 必须为非负整数或 null"
      end
      if data.key?("warmup_seconds") && !non_neg_int?(data["warmup_seconds"])
        errors << "warmup_seconds 必须为非负整数"
      end
      if data.key?("duration_seconds") && !data["duration_seconds"].nil? &&
         !non_neg_int?(data["duration_seconds"])
        errors << "duration_seconds 必须为非负整数或 null"
      end
      if data.key?("description") && !data["description"].nil? && !data["description"].is_a?(String)
        errors << "description 必须为字符串或 null"
      end

      scan_forbidden_privacy(data, "$", errors)
      ValidationResult.new(errors.empty?, errors, data["schema"], nil)
    end

    # ---- 内部各节校验 ----

    def validate_top_keys(data, errors)
      REQUIRED_TOP_KEYS.each { |key| errors << "缺少顶层必填字段 #{key}" unless data.key?(key) }
      (data.keys - REQUIRED_TOP_KEYS).each { |key| errors << "存在未声明顶层字段 #{key}" }
    end

    def validate_schema_and_identity(data, mode, errors)
      errors << "schema 必须为整数 1" unless data["schema"] == 1
      errors << "run_id 必须为非空字符串" unless non_empty_string?(data["run_id"])

      cls = data["classification"]
      unless ALLOWED_CLASSIFICATIONS.include?(cls)
        errors << "classification 必须为 baseline 或 ad_hoc（收到 #{cls.inspect}）"
      end
      if mode == :baseline && cls != "baseline"
        errors << "正式基线校验要求 classification=baseline（收到 #{cls.inspect}）"
      end

      rec = data["recorded_at"]
      if !non_empty_string?(rec) || !RFC3339_STRICT.match?(rec)
        errors << "recorded_at 必须为带时区偏移或 Z 的 RFC3339 时间戳（收到 #{rec.inspect}）"
      else
        begin
          Time.iso8601(rec)
        rescue ArgumentError
          errors << "recorded_at 不是合法 RFC3339 时间戳（#{rec.inspect}）"
        end
      end
    end

    def validate_scenario(sc, errors)
      unless sc.is_a?(Hash)
        errors << "scenario 必须为 Object"
        return
      end
      allowed = %w[id name kind workload_mode config_ref description]
      (sc.keys - allowed).each { |k| errors << "scenario 存在未声明字段 #{k}" }
      errors << "scenario.id 必须为非空字符串" unless non_empty_string?(sc["id"])
      errors << "scenario.name 必须为非空字符串" unless non_empty_string?(sc["name"])
      errors << "scenario.kind 非法（#{sc["kind"].inspect}）" unless ALLOWED_SCENARIO_KINDS.include?(sc["kind"])
      errors << "scenario.workload_mode 必须为 open_loop 或 closed_loop" unless ALLOWED_WORKLOAD_MODES.include?(sc["workload_mode"])

      ref = sc["config_ref"]
      if !non_empty_string?(ref)
        errors << "scenario.config_ref 必须为非空字符串"
      elsif unsafe_relative_ref?(ref)
        errors << "scenario.config_ref 必须为仓库相对路径（禁止绝对路径或 .. 穿越：#{ref.inspect}）"
      end
      if sc.key?("description") && !sc["description"].nil? && !sc["description"].is_a?(String)
        errors << "scenario.description 必须为字符串或 null"
      end
    end

    def validate_build(build, classification, mode, errors)
      unless build.is_a?(Hash)
        errors << "build 必须为 Object"
        return
      end
      required = %w[
        git_commit tree_state build_flags crystal_version sqlite_version
        binary_sha256 lockfile_sha256
      ]
      allowed = required + %w[binary_sha256_missing_reason]
      required.each { |k| errors << "build 缺少必填字段 #{k}" unless build.key?(k) }
      (build.keys - allowed).each { |k| errors << "build 存在未声明字段 #{k}" }

      strict_baseline = classification == "baseline" || mode == :baseline

      commit = build["git_commit"]
      errors << "build.git_commit 必须为 40 位小写十六进制 SHA" unless commit.is_a?(String) && HEX40.match?(commit)

      tree = build["tree_state"]
      unless ALLOWED_TREE_STATES.include?(tree)
        errors << "build.tree_state 必须为 clean 或 dirty（收到 #{tree.inspect}）"
      end
      if tree == "dirty" && strict_baseline
        errors << "dirty 构建只能标 ad_hoc，不能进入正式基线（classification=#{classification.inspect}）"
      end

      flags = build["build_flags"]
      unless flags.is_a?(Array) && flags.all? { |f| f.is_a?(String) }
        errors << "build.build_flags 必须为字符串数组"
      end

      %w[crystal_version sqlite_version].each do |field|
        val = build[field]
        if !non_empty_string?(val)
          errors << "build.#{field} 必须为非空字符串"
        elsif strict_baseline && unknown_placeholder?(val)
          errors << "正式基线禁止 build.#{field}=#{val.inspect}（工具链版本缺失）"
        end
      end

      lock_sha = build["lockfile_sha256"]
      errors << "build.lockfile_sha256 必须为 64 位小写 SHA-256" unless lock_sha.is_a?(String) && HEX64.match?(lock_sha)

      if build.key?("binary_sha256_missing_reason") && !build["binary_sha256_missing_reason"].nil? &&
         !build["binary_sha256_missing_reason"].is_a?(String)
        errors << "build.binary_sha256_missing_reason 必须为字符串或 null"
      end

      if build.key?("binary_sha256")
        bin_sha = build["binary_sha256"]
        if bin_sha.nil?
          if strict_baseline
            errors << "正式基线必须提供 64 位 build.binary_sha256"
          elsif !non_empty_string?(build["binary_sha256_missing_reason"])
            errors << "build.binary_sha256 为 null 时必须提供 build.binary_sha256_missing_reason"
          end
        elsif !(bin_sha.is_a?(String) && HEX64.match?(bin_sha))
          errors << "build.binary_sha256 必须为 64 位小写 SHA-256 或 null"
        end
      end
    end

    def validate_machine(machine, classification, mode, errors)
      unless machine.is_a?(Hash)
        errors << "machine 必须为 Object"
        return
      end
      required = %w[
        host_alias os kernel arch cpu_model logical_cores memory_total_bytes
        filesystem runtime_mode background_load disallowed_probes_excluded
      ]
      allowed = required + %w[missing_fields]
      required.each { |k| errors << "machine 缺少必填字段 #{k}" unless machine.key?(k) }
      (machine.keys - allowed).each { |k| errors << "machine 存在未声明字段 #{k}" }

      strict_baseline = classification == "baseline" || mode == :baseline

      %w[host_alias os kernel arch runtime_mode].each do |field|
        val = machine[field]
        if !non_empty_string?(val)
          errors << "machine.#{field} 必须为非空字符串"
        elsif strict_baseline && unknown_placeholder?(val)
          errors << "正式基线禁止 machine.#{field}=#{val.inspect}（环境字段缺失）"
        end
      end

      missing = {}
      if machine.key?("missing_fields")
        raw_missing = machine["missing_fields"]
        if raw_missing.is_a?(Hash) && raw_missing.all? { |k, v| MACHINE_NULLABLE_FIELDS.include?(k) && non_empty_string?(v) }
          missing = raw_missing
        else
          errors << "machine.missing_fields 必须为白名单可空字段到非空原因的映射（允许键：#{MACHINE_NULLABLE_FIELDS.join(", ")}）"
        end
      end

      validate_nullable_with_reason(machine, "cpu_model", missing, errors) { |v| non_empty_string?(v) }
      validate_nullable_with_reason(machine, "logical_cores", missing, errors) { |v| pos_int?(v) }
      validate_nullable_with_reason(machine, "memory_total_bytes", missing, errors) { |v| pos_int?(v) }
      validate_nullable_with_reason(machine, "filesystem", missing, errors) { |v| non_empty_string?(v) }

      probes = machine["disallowed_probes_excluded"]
      unless probes.is_a?(Hash) && probes.keys.sort == %w[power temperature] &&
             probes["temperature"] == false && probes["power"] == false
        errors << "machine.disallowed_probes_excluded 必须显式声明 temperature=false 且 power=false（首批不采温度与电源）"
      end

      validate_background_load(machine["background_load"], errors)
    end

    def validate_background_load(bg, errors)
      unless bg.is_a?(Hash)
        errors << "machine.background_load 必须为 Object"
        return
      end
      required = %w[
        load_avg_1m load_avg_5m load_avg_15m cpu_busy_pct
        memory_used_pct sampling_window_ms missing_fields
      ]
      required.each { |k| errors << "machine.background_load 缺少必填字段 #{k}" unless bg.key?(k) }
      (bg.keys - required).each { |k| errors << "machine.background_load 存在未声明字段 #{k}" }

      missing = {}
      raw_missing = bg["missing_fields"]
      if raw_missing.is_a?(Hash) && raw_missing.all? { |k, v| BG_NULLABLE_FIELDS.include?(k) && non_empty_string?(v) }
        missing = raw_missing
      else
        errors << "machine.background_load.missing_fields 必须为白名单可空字段到非空原因的映射"
      end

      %w[load_avg_1m load_avg_5m load_avg_15m].each do |field|
        validate_nullable_with_reason(bg, field, missing, errors, prefix: "machine.background_load") do |v|
          non_neg_number?(v)
        end
      end
      %w[cpu_busy_pct memory_used_pct].each do |field|
        validate_nullable_with_reason(bg, field, missing, errors, prefix: "machine.background_load") do |v|
          non_neg_number?(v) && v <= 100
        end
      end
      validate_nullable_with_reason(bg, "sampling_window_ms", missing, errors, prefix: "machine.background_load") do |v|
        non_neg_int?(v)
      end
    end

    def validate_load(load, errors)
      unless load.is_a?(Hash)
        errors << "load 必须为 Object"
        return
      end
      required = %w[
        sessions active_sessions execution_concurrency arrival_rate_msg_per_sec
        burst_size message_bytes injection_window_ms distribution
      ]
      required.each { |k| errors << "load 缺少必填字段 #{k}" unless load.key?(k) }
      (load.keys - required).each { |k| errors << "load 存在未声明字段 #{k}" }

      %w[sessions active_sessions execution_concurrency message_bytes].each do |field|
        errors << "load.#{field} 必须为非负整数" unless non_neg_int?(load[field])
      end
      if non_neg_int?(load["sessions"]) && non_neg_int?(load["active_sessions"]) &&
         load["active_sessions"] > load["sessions"]
        errors << "load.active_sessions 不能大于 load.sessions"
      end
      if load.key?("arrival_rate_msg_per_sec") && !load["arrival_rate_msg_per_sec"].nil? &&
         !non_neg_number?(load["arrival_rate_msg_per_sec"])
        errors << "load.arrival_rate_msg_per_sec 必须为非负数或 null"
      end
      if load.key?("burst_size") && !load["burst_size"].nil? && !non_neg_int?(load["burst_size"])
        errors << "load.burst_size 必须为非负整数或 null"
      end
      if load.key?("injection_window_ms") && !load["injection_window_ms"].nil? &&
         !non_neg_int?(load["injection_window_ms"])
        errors << "load.injection_window_ms 必须为非负整数或 null"
      end
      errors << "load.distribution 必须为非空字符串" unless non_empty_string?(load["distribution"])
    end

    def validate_measurement(meas, errors)
      unless meas.is_a?(Hash)
        errors << "measurement 必须为 Object"
        return
      end
      required = %w[
        clock_domain cross_process_merged sample_retention_policy
        raw_samples_in_git event_sample_count sampler_failures
      ]
      required.each { |k| errors << "measurement 缺少必填字段 #{k}" unless meas.key?(k) }
      (meas.keys - required).each { |k| errors << "measurement 存在未声明字段 #{k}" }

      errors << "measurement.clock_domain 非法" unless ALLOWED_CLOCK_DOMAINS.include?(meas["clock_domain"])
      errors << "measurement.cross_process_merged 必须为布尔值" unless bool?(meas["cross_process_merged"])
      if meas["clock_domain"] == "monotonic_single_process" && meas["cross_process_merged"] == true
        errors << "measurement.clock_domain=monotonic_single_process 与 cross_process_merged=true 矛盾"
      end
      errors << "measurement.sample_retention_policy 必须为 keep_last_5" unless meas["sample_retention_policy"] == "keep_last_5"
      errors << "measurement.raw_samples_in_git 必须为 false（逐事件样本不得入 Git）" unless meas["raw_samples_in_git"] == false
      errors << "measurement.event_sample_count 必须为非负整数" unless non_neg_int?(meas["event_sample_count"])

      sf = meas["sampler_failures"]
      unless sf.is_a?(Array)
        errors << "measurement.sampler_failures 必须为数组"
        return
      end
      sf.each_with_index do |item, idx|
        unless item.is_a?(Hash) && non_empty_string?(item["code"]) && non_empty_string?(item["message"]) &&
               (item.keys - %w[code message]).empty?
          errors << "measurement.sampler_failures[#{idx}] 必须为 {code, message}"
        end
      end
    end

    # 只校验类型、分位单调与正确性一致性，绝不设 p95 / throughput 绝对数值门槛（验收②）
    def validate_summary(sum, classification, mode, failures, measurement, errors)
      unless sum.is_a?(Hash)
        errors << "summary 必须为 Object"
        return
      end
      required = %w[
        measured correctness_passed admitted completed rejected errors
        drain_time_ms throughput_msg_per_sec latency_ms
      ]
      required.each { |k| errors << "summary 缺少必填字段 #{k}" unless sum.key?(k) }
      (sum.keys - required).each { |k| errors << "summary 存在未声明字段 #{k}" }

      errors << "summary.measured 必须为布尔值" unless bool?(sum["measured"])
      errors << "summary.correctness_passed 必须为布尔值" unless bool?(sum["correctness_passed"])

      strict_baseline = classification == "baseline" || mode == :baseline
      if strict_baseline && sum["measured"] != true
        errors << "正式基线 summary.measured 必须为 true（未实测占位结果只能标 ad_hoc）"
      end

      %w[admitted completed rejected errors].each do |field|
        next unless sum.key?(field)

        val = sum[field]
        errors << "summary.#{field} 必须为非负整数或 null" unless val.nil? || non_neg_int?(val)
      end
      %w[drain_time_ms throughput_msg_per_sec].each do |field|
        next unless sum.key?(field)

        val = sum[field]
        errors << "summary.#{field} 必须为非负数或 null" unless val.nil? || non_neg_number?(val)
      end

      validate_latency_ms(sum["latency_ms"], errors)
      validate_measured_consistency(sum, measurement, errors)

      has_failures = failures.is_a?(Array) && !failures.empty?
      has_sampler_failures = measurement.is_a?(Hash) && measurement["sampler_failures"].is_a?(Array) &&
                             !measurement["sampler_failures"].empty?
      if sum["correctness_passed"] == true && (has_failures || has_sampler_failures)
        errors << "failures 或 sampler_failures 非空时，summary.correctness_passed 不得为 true"
      end
    end

    def validate_latency_ms(lat, errors)
      unless lat.is_a?(Hash)
        errors << "summary.latency_ms 必须为 Object"
        return
      end
      lat_keys = %w[p50 p95 p99 max]
      values = []
      lat_keys.each do |k|
        unless lat.key?(k)
          errors << "summary.latency_ms 缺少 #{k}"
          next
        end
        val = lat[k]
        if val.nil?
          next
        elsif !non_neg_number?(val)
          errors << "summary.latency_ms.#{k} 必须为非负数或 null"
        else
          values << [k, val]
        end
      end
      (lat.keys - lat_keys).each { |k| errors << "summary.latency_ms 存在未声明字段 #{k}" }

      values.each_cons(2) do |(k1, v1), (k2, v2)|
        if v1 > v2
          errors << "summary.latency_ms 分位违背单调非降：#{k1}(#{v1}) > #{k2}(#{v2})"
        end
      end
    end

    def validate_measured_consistency(sum, measurement, errors)
      return unless sum["measured"] == true

      if measurement.is_a?(Hash) && measurement["clock_domain"] == "unmeasured"
        errors << "summary.measured=true 时 measurement.clock_domain 不得为 unmeasured"
      end
      if sum["admitted"].nil? && sum["completed"].nil? && sum["drain_time_ms"].nil?
        errors << "summary.measured=true 时 admitted/completed/drain_time_ms 不得全为 null"
      end
    end

    def validate_contamination(contam, errors)
      unless contam.is_a?(Hash)
        errors << "contamination 必须为 Object"
        return
      end
      if contam.key?("clean")
        errors << "contamination 禁止使用 clean 布尔字段（§5.2 仅允许 not_observed/suspected/unmeasured）"
      end
      (contam.keys - %w[status reasons notes]).each { |k| errors << "contamination 存在未声明字段 #{k}" }

      status = contam["status"]
      unless ALLOWED_CONTAMINATION_STATUSES.include?(status)
        errors << "contamination.status 必须为 not_observed/suspected/unmeasured（收到 #{status.inspect}）"
      end
      reasons = contam["reasons"]
      unless reasons.is_a?(Array) && reasons.all? { |r| non_empty_string?(r) }
        errors << "contamination.reasons 必须为非空字符串数组"
      end
      if status == "suspected" && reasons.is_a?(Array) && reasons.empty?
        errors << "contamination.status=suspected 时必须提供非空 reasons"
      end
      if contam.key?("notes") && !contam["notes"].nil? && !contam["notes"].is_a?(String)
        errors << "contamination.notes 必须为字符串或 null"
      end
    end

    def validate_failures(failures, errors)
      unless failures.is_a?(Array)
        errors << "failures 必须为数组"
        return
      end
      failures.each_with_index do |item, idx|
        unless item.is_a?(Hash) && non_empty_string?(item["code"]) &&
               non_empty_string?(item["stage"]) && non_empty_string?(item["message"]) &&
               (item.keys - %w[code stage message count]).empty? &&
               (item["count"].nil? || pos_int?(item["count"]))
          errors << "failures[#{idx}] 必须为 {code, stage, message[, count]}"
        end
      end
    end

    def scan_forbidden_privacy(obj, path, errors)
      case obj
      when Hash
        obj.each do |key, val|
          norm = camel_to_snake(key.to_s)
          if FORBIDDEN_KEYS.include?(norm) || FORBIDDEN_KEY_PATTERN.match?(norm)
            errors << "隐私边界拦截：#{path}.#{key} 禁止保存凭据、真实消息或完整进程命令行"
          end
          scan_forbidden_privacy(val, "#{path}.#{key}", errors)
        end
      when Array
        obj.each_with_index { |val, idx| scan_forbidden_privacy(val, "#{path}[#{idx}]", errors) }
      when String
        if SECRET_VALUE_PATTERNS.any? { |pat| pat.match?(obj) }
          errors << "隐私边界拦截：#{path} 检测到疑似凭据或私钥内容"
        end
      end
    end

    def validate_nullable_with_reason(hash, field, missing, errors, prefix: "machine")
      unless hash.key?(field)
        errors << "#{prefix} 缺少字段 #{field}"
        return
      end
      val = hash[field]
      if val.nil?
        unless non_empty_string?(missing[field])
          errors << "#{prefix}.#{field} 为 null 时必须在 #{prefix}.missing_fields[#{field.inspect}] 给出原因"
        end
      elsif !yield(val)
        errors << "#{prefix}.#{field} 类型或取值非法（#{val.inspect}）"
      end
    end

    def unsafe_relative_ref?(ref)
      return true if ref.start_with?("/", "\\") || WINDOWS_DRIVE.match?(ref)

      ref.tr("\\", "/").split("/").include?("..")
    end

    def unknown_placeholder?(val)
      val.is_a?(String) && val.strip.downcase == "unknown"
    end

    def camel_to_snake(text)
      text.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
        .gsub(/([a-z\d])([A-Z])/, '\1_\2')
        .tr("-", "_")
        .downcase
    end

    def non_empty_string?(val)
      val.is_a?(String) && !val.strip.empty?
    end

    def bool?(val)
      val == true || val == false
    end

    def non_neg_int?(val)
      val.is_a?(Integer) && val >= 0
    end

    def pos_int?(val)
      val.is_a?(Integer) && val > 0
    end

    def non_neg_number?(val)
      val.is_a?(Numeric) && !val.is_a?(Complex) && (val.is_a?(Integer) || val.finite?) && val >= 0
    end
  end
end
