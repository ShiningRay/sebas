# frozen_string_literal: true
# encoding: UTF-8

require "fileutils"
require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../support/repo_paths"
require_relative "../../../bench/lib/sebas_bench"

class TestBenchRegressions < Minitest::Test
  BENCH_DIR = RepoPaths.join("bench")
  VERIFY_BIN = File.join(BENCH_DIR, "bin", "bench-verify")
  GEN_BIN = File.join(BENCH_DIR, "bin", "bench-gen")
  EXAMPLE_CFG = File.join(BENCH_DIR, "examples", "run-config.admission-burst.json")

  def baseline_doc
    {
      "schema" => 1,
      "run_id" => "sk-admission-burst-run01",
      "classification" => "baseline",
      "recorded_at" => "2026-12-02T10:00:00Z",
      "scenario" => {
        "id" => "admission-burst-10s",
        "name" => "Admission burst",
        "kind" => "admission_burst",
        "workload_mode" => "open_loop",
        "config_ref" => "bench/examples/run-config.admission-burst.json",
        "description" => nil,
      },
      "build" => {
        "git_commit" => "a" * 40,
        "tree_state" => "clean",
        "build_flags" => ["--release"],
        "crystal_version" => "Crystal 1.22.1",
        "sqlite_version" => "3.46.0",
        "binary_sha256" => "b" * 64,
        "lockfile_sha256" => "c" * 64,
      },
      "machine" => {
        "host_alias" => "bench-box-01",
        "os" => "linux",
        "kernel" => "Linux 6.8",
        "arch" => "x86_64",
        "cpu_model" => "Example CPU",
        "logical_cores" => 8,
        "memory_total_bytes" => 17_179_869_184,
        "filesystem" => "ext4",
        "runtime_mode" => "dedicated_fixed_host",
        "missing_fields" => {},
        "background_load" => {
          "load_avg_1m" => 0.1,
          "load_avg_5m" => 0.1,
          "load_avg_15m" => 0.1,
          "cpu_busy_pct" => 1.0,
          "memory_used_pct" => 20.0,
          "sampling_window_ms" => 5000,
          "missing_fields" => {},
        },
        "disallowed_probes_excluded" => { "temperature" => false, "power" => false },
      },
      "load" => {
        "sessions" => 10,
        "active_sessions" => 10,
        "execution_concurrency" => 4,
        "arrival_rate_msg_per_sec" => nil,
        "burst_size" => 200,
        "message_bytes" => 512,
        "injection_window_ms" => 1000,
        "distribution" => "uniform_burst",
      },
      "measurement" => {
        "clock_domain" => "monotonic_single_process",
        "cross_process_merged" => false,
        "sample_retention_policy" => "keep_last_5",
        "raw_samples_in_git" => false,
        "event_sample_count" => 200,
        "sampler_failures" => [],
      },
      "summary" => {
        "measured" => true,
        "correctness_passed" => true,
        "admitted" => 200,
        "completed" => 200,
        "rejected" => 0,
        "errors" => 0,
        "drain_time_ms" => 42.5,
        "throughput_msg_per_sec" => 4705.8,
        "latency_ms" => { "p50" => 1.2, "p95" => 4.5, "p99" => 8.1, "max" => 12.0 },
      },
      "contamination" => { "status" => "not_observed", "reasons" => [], "notes" => nil },
      "failures" => [],
    }
  end

  def test_blocker1_config_ref_never_leaks_absolute_path_and_validator_blocks_traversal
    # 阻断 #1：bench-gen 传入绝对路径必须归一化为仓库相对路径，仓库外退回 basename
    Dir.mktmpdir("sebas-bench-cfgref") do |dir|
      out_path = File.join(dir, "nested", "out.json")
      stdout, stderr, st = Open3.capture3(
        RbConfig.ruby, GEN_BIN,
        "--config", File.expand_path(EXAMPLE_CFG),
        "--output", out_path,
        "--run-id", "rel-check",
        "--repo-root", RepoPaths::ROOT
      )
      assert st.success?, "#{stderr} #{stdout}"
      parsed = JSON.parse(File.read(out_path, encoding: "UTF-8"))
      assert_equal "bench/examples/run-config.admission-burst.json", parsed["scenario"]["config_ref"]

      # 仓库外配置仅落 basename，不暴露宿主机绝对路径
      ext_cfg = File.join(dir, "ext-cfg.json")
      FileUtils.cp(EXAMPLE_CFG, ext_cfg)
      out2, err2, st2 = Open3.capture3(
        RbConfig.ruby, GEN_BIN, "--config", ext_cfg, "--run-id", "ext-check", "--repo-root", RepoPaths::ROOT
      )
      assert st2.success?, "#{err2} #{out2}"
      assert_equal "ext-cfg.json", JSON.parse(out2)["scenario"]["config_ref"]
    end

    # Validator 拒绝绝对路径、Windows 盘符与 .. 穿越
    ["/etc/bench.json", "C:/Users/alice/cfg.json", "../secret/cfg.json"].each do |bad_ref|
      doc = baseline_doc
      doc["scenario"]["config_ref"] = bad_ref
      refute SebasBench::Validator.validate_result(doc).ok?, "应拒绝 config_ref=#{bad_ref}"
    end
  end

  def test_blocker2_baseline_rejects_unknown_toolchain_and_machine_fields
    %w[crystal_version sqlite_version].each do |field|
      doc = baseline_doc
      doc["build"][field] = "unknown"
      refute SebasBench::Validator.validate_result(doc, mode: :baseline).ok?, "baseline 应拒绝 build.#{field}=unknown"
      doc["classification"] = "ad_hoc"
      assert SebasBench::Validator.validate_result(doc, mode: :ad_hoc).ok?
    end

    %w[os kernel arch].each do |field|
      doc = baseline_doc
      doc["machine"][field] = "unknown"
      refute SebasBench::Validator.validate_result(doc, mode: :baseline).ok?, "baseline 应拒绝 machine.#{field}=unknown"
    end
  end

  def test_blocker3_schema_and_validator_alignment_no_missing_required_or_optional_drift
    # run-config 可选字段类型校验
    base_cfg = JSON.parse(File.read(EXAMPLE_CFG, encoding: "UTF-8"))
    [
      ["burst_size", 0],
      ["arrival_rate_msg_per_sec", -1],
      ["injection_window_ms", -5],
      ["warmup_seconds", -1],
      ["duration_seconds", "10s"],
      ["description", 123],
    ].each do |field, bad_val|
      cfg = base_cfg.merge(field => bad_val)
      refute SebasBench::Validator.validate_run_config(cfg).ok?, "run-config 非法 #{field}=#{bad_val.inspect} 必须拒绝"
    end

    # result-v1 Schema 必填键删除均拒绝（含 ad_hoc 下删除 build.binary_sha256）
    doc_no_bin_key = baseline_doc
    doc_no_bin_key["classification"] = "ad_hoc"
    doc_no_bin_key["build"].delete("binary_sha256")
    doc_no_bin_key["build"]["binary_sha256_missing_reason"] = "missing"
    refute SebasBench::Validator.validate_result(doc_no_bin_key, mode: :ad_hoc).ok?

    doc_no_admitted = baseline_doc
    doc_no_admitted["summary"].delete("admitted")
    refute SebasBench::Validator.validate_result(doc_no_admitted).ok?

    doc_no_burst_key = baseline_doc
    doc_no_burst_key["load"].delete("burst_size")
    refute SebasBench::Validator.validate_result(doc_no_burst_key).ok?

    doc_no_sw = baseline_doc
    doc_no_sw["machine"]["background_load"].delete("sampling_window_ms")
    refute SebasBench::Validator.validate_result(doc_no_sw).ok?

    # missing_fields=false 不得被 || {} 吞掉；notes/description 必须为 string|null
    doc_bad_mf = baseline_doc
    doc_bad_mf["machine"]["missing_fields"] = false
    refute SebasBench::Validator.validate_result(doc_bad_mf).ok?

    doc_bad_notes = baseline_doc
    doc_bad_notes["contamination"]["notes"] = 42
    refute SebasBench::Validator.validate_result(doc_bad_notes).ok?
  end

  def test_blocker4_artifacts_blocks_entire_repo_root_and_prunes_safely_by_timestamp
    Dir.mktmpdir("sebas-bench-guard") do |root|
      fake_repo = File.join(root, "repo")
      FileUtils.mkdir_p(File.join(fake_repo, "bench", "tmp"))
      doc = baseline_doc

      # 禁止落在 repo_root 内任何位置（不仅是 bench/results/）
      assert_raises(SebasBench::Generator::GenerationError) do
        SebasBench::Generator.write_run_artifacts(
          artifacts_root: File.join(fake_repo, "bench", "tmp"),
          run_id: "r1",
          summary_hash: doc,
          repo_root: fake_repo
        )
      end

      # prune_old_runs：不误删非 benchmark 子目录，且最新写入的字典序靠前 run_id 不被误裁
      ext = File.join(root, "ext")
      unrelated = File.join(ext, "aaa-keep-unrelated-dir")
      FileUtils.mkdir_p(unrelated)
      File.write(File.join(unrelated, "note.txt"), "do not delete", encoding: "UTF-8")

      (1..5).each do |idx|
        d = baseline_doc.merge(
          "run_id" => "run-0#{idx}",
          "recorded_at" => format("2026-12-02T10:0%d:00Z", idx)
        )
        SebasBench::Generator.write_run_artifacts(
          artifacts_root: ext, run_id: "run-0#{idx}", summary_hash: d, keep_last: 5, repo_root: fake_repo
        )
      end

      # 写入第 6 轮：名字字典序最靠前（aaa-newest）但时间最新，必须保留它并删掉最老的 run-01
      newest = baseline_doc.merge("run_id" => "aaa-newest", "recorded_at" => "2026-12-02T11:00:00Z")
      receipt = SebasBench::Generator.write_run_artifacts(
        artifacts_root: ext, run_id: "aaa-newest", summary_hash: newest, keep_last: 5, repo_root: fake_repo
      )
      assert_equal ["run-01"], receipt["pruned_runs"]
      assert Dir.exist?(File.join(ext, "aaa-newest"))
      assert Dir.exist?(unrelated), "非 run 目录（无 summary.json）绝不得被裁剪误删"
    end
  end

  def test_must_fix1_latency_monotonicity_measured_and_clock_domain_consistency
    # 延迟分位倒挂拒绝
    doc_inv = baseline_doc
    doc_inv["summary"]["latency_ms"] = { "p50" => 100.0, "p95" => 10.0, "p99" => 5.0, "max" => 1.0 }
    refute SebasBench::Validator.validate_result(doc_inv).ok?

    # measured=true 与 clock_domain=unmeasured 矛盾拒绝
    doc_unm = baseline_doc
    doc_unm["measurement"]["clock_domain"] = "unmeasured"
    refute SebasBench::Validator.validate_result(doc_unm).ok?

    # monotonic_single_process 与 cross_process_merged=true 矛盾拒绝
    doc_cross = baseline_doc
    doc_cross["measurement"]["cross_process_merged"] = true
    refute SebasBench::Validator.validate_result(doc_cross).ok?

    # recorded_at 缺时区拒绝
    doc_no_tz = baseline_doc
    doc_no_tz["recorded_at"] = "2026-12-02T10:00:00"
    refute SebasBench::Validator.validate_result(doc_no_tz).ok?
  end

  def test_must_fix2_and_3_and_4_macos_loadavg_privacy_variants_and_cli_exit2
    # 应修 #2：os="macos" 真正调用 sysctl -n vm.loadavg
    called = false
    mac_runner = lambda do |argv, chdir:|
      called = (argv == ["sysctl", "-n", "vm.loadavg"])
      SebasBench::Metadata::CommandResult.new("{ 1.25 0.90 0.75 }\n", "", true)
    end
    bg = SebasBench::Metadata.collect_background_load(os: "macos", runner: mac_runner)
    assert called, "os='macos' 应调用 sysctl -n vm.loadavg"
    assert_in_delta 1.25, bg["load_avg_1m"], 0.001

    # 应修 #3：合法 run_id="sk-admission-burst-run01" 不误报；拦截变体键与 11 位 Base64 Basic
    assert SebasBench::Validator.validate_result(baseline_doc, mode: :baseline).ok?

    doc_var = baseline_doc
    doc_var["machine"]["missing_fields"]["user_prompt"] = "bypass attempt"
    refute SebasBench::Validator.validate_result(doc_var).ok?

    doc_basic = baseline_doc
    doc_basic["contamination"]["notes"] = "header Basic dXNlcjpwYXNz=="
    refute SebasBench::Validator.validate_result(doc_basic).ok?

    # 应修 #4：CLI 选项缺参返回退出码 2（不是未捕获异常退出码 1）
    _out, _err, st = Open3.capture3(RbConfig.ruby, GEN_BIN, "--config")
    assert_equal 2, st.exitstatus
  end
end
