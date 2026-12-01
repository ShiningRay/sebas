# frozen_string_literal: true

# auto-release.yml minor 轨 m-gate「未实测阻断」探测的行为校验。
#
# 2026-12-01 v0.3.0 minor 发版（run 46707984269）被正则误报拦下：探测直接
# `grep '阻断.*未实测\|未实测.*阻断'` 匹配门禁文档，误命中 m5-gate.md 风险
# 复核结论「三项显式未实测项……**不阻断发版**」——子串匹配吃到了「不阻断」
# 里的「阻断」。修复为 sed 剥掉否定表述后再匹配；本测试从 workflow YAML
# 提取**实际生效的 pattern**（不是测试内复制一份），对行为矩阵与 m4/m5 两份
# 真实门禁文档做回归，防止 workflow 改写时守卫被删或漂移。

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

  # 从脚本里提取 sed 剥离 pattern 与 grep 探测 pattern。
  # grep 是 BRE（`\|` 为交替），Ruby 正则用 `|`，这里做一次等价转换。
  def sanitize_pattern
    @sanitize_pattern ||= begin
      pat = workflow_script[%r{sed -E 's/(.+?)//g' "\$gate_file"}, 1]
      refute_nil pat, "m-gate 探测必须先经 sed 剥掉否定表述（防「不阻断」误报）"
      pat
    end
  end

  def probe_pattern
    @probe_pattern ||= begin
      pat = workflow_script[/grep -q '([^']+)'[,;)]?/, 1]
      refute_nil pat, "m-gate 探测必须保留 grep 判定"
      pat
    end
  end

  # 与 workflow 步骤逐语义等价的 Ruby 复算：sed s///g → gsub，grep -q → match?
  def untested_blocker?(text)
    sanitized = text.gsub(Regexp.new(sanitize_pattern), "")
    Regexp.new(probe_pattern.gsub('\\|', "|")).match?(sanitized)
  end

  # --- 行为矩阵 ---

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
end
