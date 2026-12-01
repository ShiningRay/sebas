# frozen_string_literal: true

# auto-release.yml minor 轨 m-gate「未实测阻断」探测的行为校验。
#
# 2026-12-01 v0.3.0 minor 发版（run 46707984269）被正则误报拦下：探测直接
# `grep '阻断.*未实测\|未实测.*阻断'` 匹配门禁文档，误命中 m5-gate.md 风险
# 复核结论「三项显式未实测项……**不阻断发版**」——子串匹配吃到了「不阻断」
# 里的「阻断」。修复为「还原双重否定 → 剥单重否定 → grep -c 完整计数」。
# 两轮 review 各补一条加固（均按真问题采纳）：
# ① 双重否定（「不能不阻断发版」= 断言阻断）不得被剥词误放行；
# ② 禁用 grep -q：命中即退会经 SIGPIPE 截断上游 sed，在 pipefail 下把
#    「命中」翻成非零、跳过拒绝分支——用真 shell 跑大文件夹具锁死该路径；
#    执行错误（rc≥2、计数为空、sed 报错）一律 fail-closed。
# 本测试从 workflow YAML 提取**实际生效的 pattern 与决策块**（非测试内复制），
# 守卫被删或漂移即测试失败。

require_relative "../support/boot"

class AutoReleaseMgateCheckTest < Minitest::Test
  WORKFLOW = RepoPaths.join(".github", "workflows", "auto-release.yml")
  STEP_NAME = "Verify m-gate evidence for minor releases"

  def workflow_script
    @workflow_script ||= begin
      wf = YAML.safe_load_file(WORKFLOW)
      step = wf.dig("jobs", "release", "steps").find { |s| s["name"] == STEP_NAME }
      refute_nil step, "auto-release.yml 必须保留「#{STEP_NAME}」步骤"
      step["run"]
    end
  end

  # --- 从 workflow 提取实际逻辑 ---

  # sed 程序：完整提取并拆成 s/pat/repl/g 算子（本探测只用该形态）。
  def sed_ops
    @sed_ops ||= begin
      prog = workflow_script[/sed -E '([^']+)' "\$gate_file"/, 1]
      refute_nil prog, "m-gate 探测必须先经 sed 还原双重否定/剥掉否定表述"
      prog.split(";").map do |cmd|
        m = cmd.strip.match(/\As\/(.+)\/(.*)\/g\z/m)
        refute_nil m, "只支持 s/pat/repl/g 形态的 sed 程序：#{cmd.inspect}"
        [Regexp.new(m[1]), m[2]]
      end
    end
  end

  # grep 探测 pattern（BRE，`\|` 为交替；Ruby 正则做一次等价转换）。
  def probe_pattern
    @probe_pattern ||= begin
      pat = workflow_script[/grep -c '([^']+)'[,;)]?/, 1]
      refute_nil pat, "m-gate 探测必须保留 grep -c 判定（禁用 grep -q 防 SIGPIPE 假通过）"
      pat
    end
  end

  def sanitized(text)
    sed_ops.reduce(text) { |acc, (re, repl)| acc.gsub(re, repl) }
  end

  # 与 workflow 步骤逐语义等价的 Ruby 复算（单行/短文本用）。
  def untested_blocker?(text)
    Regexp.new(probe_pattern.gsub('\\|', "|")).match?(sanitized(text))
  end

  # 真 shell 端到端：切出 workflow 里 `set +e` 起至「check passed」echo 前的
  # 决策块（含 err_file fail-closed 判定），对夹具实际执行。
  # 返回 [stdout, stderr, exitstatus]；1 = 拒绝发版，0 = 通过。
  def run_probe_shell(gate_path)
    lines = workflow_script.lines
    start_i = lines.index { |l| l.strip == "set +e" }
    refute_nil start_i, "探测块必须以 set +e 开头（临时关 errexit 取探测 rc）"
    echo_i = lines.index { |l| l.include?("m-gate check passed") }
    refute_nil echo_i, "探测块后必须有 check passed 收尾"
    refute_operator echo_i, :<, start_i, "check passed 必须在探测块之后"
    script = "set -euo pipefail\n" + lines[start_i...echo_i].join
    Dir.mktmpdir do |dir|
      path = File.join(dir, "probe.sh")
      File.write(path, script)
      # workflow 步骤里 $gate_file 由前置逻辑赋值；测试经环境变量等价注入。
      out, err, st = Open3.capture3({"gate_file" => gate_path}, "bash", path)
      raise "probe 脚本异常退出 status=#{st.exitstatus}\n#{err}" if st.exitstatus != 0 && st.exitstatus != 1

      [out, err, st.exitstatus]
    end
  end

  def with_gate_fixture(content, gate_path: nil)
    Dir.mktmpdir do |dir|
      path = gate_path || File.join(dir, "gate.md")
      File.write(path, content, encoding: "UTF-8") unless gate_path
      run_probe_shell(path)
    end
  end

  # --- 行为矩阵（Ruby 复算） ---

  def test_negated_conclusion_does_not_block
    refute untested_blocker?("三项显式未实测项已在「风险复核」节如实登记，**不阻断发版**但须在 release notes 可见"),
      "「未实测……不阻断发版」是结论句，不得误报（本次修复的原始误报样本）"
  end

  def test_all_negation_prefixes_are_stripped
    %w[不阻断 不会阻断 不再阻断 不应阻断 不得阻断 不构成阻断 不视为阻断 不算阻断 无阻断 未阻断].each do |phrase|
      refute untested_blocker?("该未实测项#{phrase}，留待后续。"),
        "「#{phrase}」属否定表述，剥掉后不得误报"
    end
  end

  def test_double_negation_still_blocks
    assert untested_blocker?("升级路径未实测，不能不阻断发版"), "「不能不阻断」= 断言阻断，剥词后必须还原并拦截"
    assert untested_blocker?("老库迁移未实测，并非不阻断"), "「并非不阻断」同理拦截"
    assert untested_blocker?("端到端未实测，不是不阻断"), "「不是不阻断」同理拦截"
  end

  def test_true_untested_blocker_still_blocks
    assert untested_blocker?("未实测项阻断发版"), "真阻断表述必须拦截"
    assert untested_blocker?("存在未实测的阻断项，须先补测再发版"), "真阻断表述必须拦截"
    assert untested_blocker?("阻断：老库升级未实测未闭环"), "阻断在前、未实测在后同样拦截"
  end

  def test_unrelated_text_does_not_block
    refute untested_blocker?("门禁九条验收全部通过，未实测项已按 §15.1 口径登记"), "无「阻断」字样不得拦截"
    refute untested_blocker?("已由 #401 修复，windows spec 恢复绿"), "普通叙述不得拦截"
  end

  # --- 真实门禁文档回归 ---

  def test_m5_gate_passes_the_probe
    refute untested_blocker?(File.read(RepoPaths.join("docs/design/review/m5-gate.md"), encoding: "UTF-8")),
      "m5-gate.md（结论 Go、未实测项不阻断）必须通过探测，否则 minor 发版被误拦"
  end

  def test_m4_gate_passes_the_probe
    refute untested_blocker?(File.read(RepoPaths.join("docs/design/review/m4-gate.md"), encoding: "UTF-8")),
      "m4-gate.md 必须通过探测"
  end

  # --- 真 shell 端到端（含 SIGPIPE 与 fail-closed 路径） ---

  def test_shell_negated_conclusion_passes
    _out, _err, st = with_gate_fixture("三项显式未实测项已如实登记，不阻断发版\n")
    assert_equal 0, st, "否定结论句在真 shell 里也必须放行"
  end

  def test_shell_double_negation_and_true_blocker_reject
    _out, _err, st = with_gate_fixture("升级路径未实测，不能不阻断发版\n")
    assert_equal 1, st, "双重否定在真 shell 里必须拒绝发版"

    # SIGPIPE 回归：首行真阻断 + 大体积填充——grep -q 命中即退会截断 sed，
    # pipefail 下翻成非零、跳过拒绝分支；grep -c 必须仍判定拒绝。
    big = "未实测项阻断发版\n" + ("填充行没有什么特别的内容，只是为了让体积足够大以触发管道缓冲行为。\n" * 3_000)
    assert_operator big.bytesize, :>, 100 * 1024, "夹具须 >100KiB 以覆盖管道缓冲"
    _out, _err, st = with_gate_fixture(big)
    assert_equal 1, st, "大文件首行真阻断必须拒绝（grep -q 的 SIGPIPE 假通过回归）"
  end

  def test_shell_execution_error_fails_closed
    Dir.mktmpdir do |dir|
      missing = File.join(dir, "not-exist.md")
      out, _err, st = run_probe_shell(missing)
      assert_equal 1, st, "探测执行失败必须 fail-closed 拒绝发版"
      assert_includes out, "probe execution failed", "须走 probe 失败分支而非静默放行（echo 走 stdout）"
    end
  end

  def test_shell_real_gates_pass
    %w[m5-gate.md m4-gate.md].each do |name|
      path = RepoPaths.join("docs/design/review", name)
      _out, _err, st = with_gate_fixture(nil, gate_path: path)
      assert_equal 0, st, "#{name} 在真 shell 探测里必须放行"
    end
  end
end
