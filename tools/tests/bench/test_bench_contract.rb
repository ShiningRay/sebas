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

class TestBenchContract < Minitest::Test
  BENCH_DIR = RepoPaths.join("bench")
  VERIFY_BIN = File.join(BENCH_DIR, "bin", "bench-verify")
  GEN_BIN = File.join(BENCH_DIR, "bin", "bench-gen")
  EXAMPLE_CFG = File.join(BENCH_DIR, "examples", "run-config.admission-burst.json")
  EXAMPLE_RES = File.join(BENCH_DIR, "examples", "result-v1.example.json")

  def valid_baseline_doc
    {
      "schema" => 1,
      "run_id" => "20261202T100000Z-admission-burst",
      "classification" => "baseline",
      "recorded_at" => "2026-12-02T10:00:00Z",
      "scenario" => {
        "id" => "admission-burst-10s",
        "name" => "Admission burst 10 sessions",
        "kind" => "admission_burst",
        "workload_mode" => "open_loop",
        "config_ref" => "bench/examples/run-config.admission-burst.json",
        "description" => "synthetic test fixture",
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
          "load_avg_1m" => 0.12,
          "load_avg_5m" => 0.15,
          "load_avg_15m" => 0.10,
          "cpu_busy_pct" => 2.5,
          "memory_used_pct" => 31.0,
          "sampling_window_ms" => 5000,
          "missing_fields" => {},
        },
        "disallowed_probes_excluded" => {
          "temperature" => false,
          "power" => false,
        },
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
      "contamination" => {
        "status" => "not_observed",
        "reasons" => [],
        "notes" => nil,
      },
      "failures" => [],
    }
  end

  def test_checked_in_schemas_and_examples_are_valid
    %w[result-v1.schema.json run-config-v1.schema.json].each do |name|
      parsed = JSON.parse(File.read(File.join(BENCH_DIR, "schema", name), encoding: "UTF-8"))
      assert_equal "object", parsed["type"]
    end

    cfg_res = SebasBench::Validator.validate_run_config(JSON.parse(File.read(EXAMPLE_CFG, encoding: "UTF-8")))
    assert cfg_res.ok?, cfg_res.errors.join("; ")

    # 示例摘要是未实测占位：ad-hoc 模式通过，正式 --baseline 模式拒绝（防止示例被当实测基线）
    ex_res = SebasBench::Validator.validate_result_file(EXAMPLE_RES, mode: :auto)
    assert ex_res.ok?, ex_res.errors.join("; ")

    ex_base = SebasBench::Validator.validate_result_file(EXAMPLE_RES, mode: :baseline)
    refute ex_base.ok?, "未实测占位示例绝不得通过 --baseline 校验"
  end

  def test_valid_baseline_and_no_latency_or_throughput_thresholds
    doc = valid_baseline_doc
    assert SebasBench::Validator.validate_result(doc, mode: :baseline).ok?

    # 验收②：verify 只校验结构、单调性与来源，不设任何 p95 或吞吐绝对数值门槛
    doc["summary"]["latency_ms"]["p95"] = 999_999.9
    doc["summary"]["latency_ms"]["p99"] = 2_000_000.0
    doc["summary"]["latency_ms"]["max"] = 5_000_000.0
    doc["summary"]["throughput_msg_per_sec"] = 0.0001
    res = SebasBench::Validator.validate_result(doc, mode: :baseline)
    assert res.ok?, "verify 不得按 p95/吞吐数值拒绝合法结构：#{res.errors.join("; ")}"
  end

  def test_rejects_missing_build_tree_toolchain_and_environment_fields
    %w[git_commit tree_state build_flags crystal_version sqlite_version lockfile_sha256].each do |field|
      doc = valid_baseline_doc
      doc["build"].delete(field)
      res = SebasBench::Validator.validate_result(doc)
      refute res.ok?, "缺失 build.#{field} 必须拒绝"
    end

    # 正式基线缺 binary_sha256 拒绝；ad-hoc 缺 binary_sha256 且无原因拒绝、有原因放行
    doc_no_bin = valid_baseline_doc
    doc_no_bin["build"]["binary_sha256"] = nil
    refute SebasBench::Validator.validate_result(doc_no_bin, mode: :baseline).ok?

    doc_no_bin["classification"] = "ad_hoc"
    refute SebasBench::Validator.validate_result(doc_no_bin, mode: :ad_hoc).ok?

    doc_no_bin["build"]["binary_sha256_missing_reason"] = "uncompiled metadata probe"
    assert SebasBench::Validator.validate_result(doc_no_bin, mode: :ad_hoc).ok?

    # 机器采样缺失写 null 但未登记 missing_fields 原因 → 拒绝
    doc_missing = valid_baseline_doc
    doc_missing["machine"]["cpu_model"] = nil
    refute SebasBench::Validator.validate_result(doc_missing).ok?

    doc_missing["machine"]["missing_fields"]["cpu_model"] = "not exposed in container"
    assert SebasBench::Validator.validate_result(doc_missing).ok?

    # 首批不采温度与电源：任意一项置 true 即拒绝
    doc_temp = valid_baseline_doc
    doc_temp["machine"]["disallowed_probes_excluded"]["temperature"] = true
    refute SebasBench::Validator.validate_result(doc_temp).ok?
  end

  def test_dirty_build_only_allowed_as_ad_hoc_never_baseline
    doc = valid_baseline_doc
    doc["build"]["tree_state"] = "dirty"
    doc["classification"] = "baseline"
    res = SebasBench::Validator.validate_result(doc)
    refute res.ok?
    assert_includes res.errors.join("\n"), "dirty"

    doc["classification"] = "ad_hoc"
    assert SebasBench::Validator.validate_result(doc, mode: :auto).ok?
    refute SebasBench::Validator.validate_result(doc, mode: :baseline).ok?

    # 生成器同样拒绝给 dirty 构建生成 baseline
    assert_raises(SebasBench::Generator::GenerationError) do
      SebasBench::Generator.build_result(
        run_id: "dirty-attempt",
        scenario: doc["scenario"],
        build: doc["build"],
        machine: doc["machine"],
        load: doc["load"],
        measurement: doc["measurement"],
        summary: doc["summary"],
        contamination: doc["contamination"],
        classification: "baseline"
      )
    end
  end

  def test_contamination_enum_correctness_consistency_and_privacy_guard
    # 污染状态禁止使用 clean 布尔
    doc_clean = valid_baseline_doc
    doc_clean["contamination"]["clean"] = true
    refute SebasBench::Validator.validate_result(doc_clean).ok?

    # suspected 必须附非空 reasons
    doc_susp = valid_baseline_doc
    doc_susp["contamination"] = { "status" => "suspected", "reasons" => [], "notes" => nil }
    refute SebasBench::Validator.validate_result(doc_susp).ok?

    # failures 非空时 correctness_passed 不得为 true
    doc_fail = valid_baseline_doc
    doc_fail["failures"] = [{ "code" => "lost_message", "stage" => "admission", "message" => "missing 1" }]
    refute SebasBench::Validator.validate_result(doc_fail).ok?

    doc_fail["summary"]["correctness_passed"] = false
    assert SebasBench::Validator.validate_result(doc_fail).ok?

    # 隐私红线：拦截凭据形态值与禁存键（如 cmdline/token/raw_message）
    doc_secret = valid_baseline_doc
    doc_secret["contamination"]["notes"] = "Authorization: Bearer super-secret-token-value"
    res_secret = SebasBench::Validator.validate_result(doc_secret)
    refute res_secret.ok?
    assert_includes res_secret.errors.join("\n"), "隐私边界"

    doc_cmd = valid_baseline_doc
    doc_cmd["machine"]["background_load"]["cmdline"] = "sebas gateway --token xxx"
    refute SebasBench::Validator.validate_result(doc_cmd).ok?
  end

  def test_metadata_collector_handles_clean_dirty_and_missing_tools
    Dir.mktmpdir("sebas-bench-meta") do |dir|
      lock = File.join(dir, "shard.lock")
      bin = File.join(dir, "sebas.bin")
      File.write(lock, "version: 2.0\n", encoding: "UTF-8")
      File.write(bin, "binary-bytes", encoding: "UTF-8")

      fake_runner = lambda do |argv, chdir:|
        case argv[0, 2]
        when ["git", "rev-parse"] then SebasBench::Metadata::CommandResult.new("#{"d" * 40}\n", "", true)
        when ["git", "status"]    then SebasBench::Metadata::CommandResult.new(" M src/main.cr\n", "", true)
        when ["crystal", "--version"] then SebasBench::Metadata::CommandResult.new("Crystal 1.22.1\n", "", true)
        when ["sqlite3", "--version"] then SebasBench::Metadata::CommandResult.new("3.46.0 2024-05-23\n", "", true)
        else SebasBench::Metadata::CommandResult.new("", "not found", false)
        end
      end

      build = SebasBench::Metadata.collect_build(
        repo_root: dir,
        build_flags: ["--release"],
        binary_path: bin,
        lockfile_path: lock,
        runner: fake_runner
      )
      assert_equal "d" * 40, build["git_commit"]
      assert_equal "dirty", build["tree_state"]
      assert_equal "3.46.0", build["sqlite_version"]
      assert_match(/\A[0-9a-f]{64}\z/, build["binary_sha256"])
      assert_match(/\A[0-9a-f]{64}\z/, build["lockfile_sha256"])

      machine = SebasBench::Metadata.collect_machine(
        host_alias: "ci-stub",
        os_info: { os: "windows", kernel: "win32", arch: "x86_64", cpu_model: nil,
                   logical_cores: 4, memory_total_bytes: nil, filesystem: nil },
        runner: fake_runner,
        repo_root: dir
      )
      assert_nil machine["cpu_model"]
      assert_equal false, machine["disallowed_probes_excluded"]["temperature"]
      assert_equal false, machine["disallowed_probes_excluded"]["power"]
      refute_empty machine["missing_fields"]["cpu_model"]
      refute_empty machine["background_load"]["missing_fields"]["load_avg_1m"]
    end
  end

  def test_generator_retention_keeps_last_5_runs_and_blocks_git_results_dir
    Dir.mktmpdir("sebas-bench-runs") do |root|
      fake_repo = File.join(root, "repo")
      git_results = File.join(fake_repo, "bench", "results")
      artifacts_dir = File.join(root, "external-runs")
      doc = valid_baseline_doc

      # 禁止逐事件样本落入仓库 bench/results/
      assert_raises(SebasBench::Generator::GenerationError) do
        SebasBench::Generator.write_run_artifacts(
          artifacts_root: git_results,
          run_id: "20261202T000001Z-r1",
          summary_hash: doc,
          event_samples_jsonl: "{\"event_id\":\"e1\"}\n",
          repo_root: fake_repo
        )
      end

      # 禁止不安全 run_id（穿越或 Windows 非法字符 :）
      %w[../escape a/b 2026:12:02].each do |bad_id|
        assert_raises(SebasBench::Generator::GenerationError) do
          SebasBench::Generator.write_run_artifacts(
            artifacts_root: artifacts_dir, run_id: bad_id, summary_hash: doc, repo_root: fake_repo
          )
        end
      end

      # 连续写入 7 轮，自动只保留最近 5 轮
      (1..7).each do |idx|
        run_id = format("20261202T00000%dZ-run", idx)
        run_doc = valid_baseline_doc.merge("run_id" => run_id)
        SebasBench::Generator.write_run_artifacts(
          artifacts_root: artifacts_dir,
          run_id: run_id,
          summary_hash: run_doc,
          event_samples_jsonl: "{\"run\":#{idx}}\n",
          keep_last: 5,
          repo_root: fake_repo
        )
      end

      kept = Dir.children(artifacts_dir).sort
      assert_equal 5, kept.length
      assert_equal "20261202T000003Z-run", kept.first
      assert_equal "20261202T000007Z-run", kept.last
      assert File.file?(File.join(artifacts_dir, kept.last, "summary.json"))
      assert File.file?(File.join(artifacts_dir, kept.last, "events.jsonl"))
    end
  end

  def test_cli_bench_gen_and_bench_verify_end_to_end
    Dir.mktmpdir("sebas-bench-cli") do |dir|
      out_file = File.join(dir, "generated.json")
      gen_out, gen_err, gen_st = Open3.capture3(
        RbConfig.ruby, GEN_BIN,
        "--config", EXAMPLE_CFG,
        "--output", out_file,
        "--run-id", "cli-smoke-01",
        "--repo-root", RepoPaths::ROOT
      )
      assert gen_st.success?, "bench-gen 失败：#{gen_err} #{gen_out}"
      assert File.file?(out_file)

      ver_out, ver_err, ver_st = Open3.capture3(RbConfig.ruby, VERIFY_BIN, out_file)
      assert ver_st.success?, "bench-verify 应通过生成的 ad-hoc 摘要：#{ver_err} #{ver_out}"
      parsed = JSON.parse(ver_out)
      assert_equal true, parsed["ok"]

      # 用法错误（无参数）退出码 2
      _out2, _err2, st2 = Open3.capture3(RbConfig.ruby, VERIFY_BIN)
      assert_equal 2, st2.exitstatus

      # 示例摘要按 --baseline 校验应退出码 1
      _out3, _err3, st3 = Open3.capture3(RbConfig.ruby, VERIFY_BIN, "--baseline", EXAMPLE_RES)
      assert_equal 1, st3.exitstatus
    end
  end
end
