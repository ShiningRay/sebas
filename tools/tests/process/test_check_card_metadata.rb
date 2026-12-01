# frozen_string_literal: true

# check_card_metadata 的 scope 覆盖性校验测试（#381 第 2 条）：纯逻辑离线
# 用例，不打 GitHub。判定语义与调度器 Scope.covers? 同源（两类条目）。

require_relative "../support/boot"
require_relative "../../check_card_metadata"

class CheckCardMetadataScopeCoverageTest < Minitest::Test
  def checker_for(scope)
    checker = CheckCardMetadata.new(1)
    checker.instance_variable_set(:@problems, [])
    checker.instance_variable_set(:@notes, [])
    checker.send(:check_scope_coverage, {"scope" => scope})
    checker
  end

  def test_src_coverage_without_spec_is_problem
    checker = checker_for(["src/orchestration/"])
    assert_includes checker.instance_variable_get(:@problems).join, "spec/"
  end

  def test_src_with_spec_coverage_passes
    checker = checker_for(["src/orchestration/", "spec/orchestration/"])
    assert_empty checker.instance_variable_get(:@problems)
  end

  # 覆盖判定必须走样本路径匹配：窄条目 spec/providers/ 不以 spec/ 字面量
  # 开头，但样本 spec/providers/x_spec.cr 落在其中即算覆盖（#381 判据）。
  def test_narrow_spec_subdirectory_counts_as_covered
    checker = checker_for(["src/", "spec/providers/"])
    assert_empty checker.instance_variable_get(:@problems)
  end

  def test_tools_code_without_tools_tests_is_problem
    checker = checker_for(["tools/setup_process_labels.rb"])
    assert_includes checker.instance_variable_get(:@problems).join, "tools/tests/"
  end

  def test_tools_with_tests_coverage_passes
    checker = checker_for(["tools/"])
    assert_empty checker.instance_variable_get(:@problems)
  end

  def test_src_without_docs_is_note_not_problem
    checker = checker_for(["src/orchestration/", "spec/orchestration/"])
    assert_empty checker.instance_variable_get(:@problems) # docs/ 只提示不报错
    assert_includes checker.instance_variable_get(:@notes).join, "docs/"
  end

  # #381 第 1 条合入后，单文件条目降级为提示（建议改声明所在目录）。
  def test_file_entry_is_note_not_problem
    checker = checker_for(["tools/setup_process_labels.rb", "tools/tests/"])
    assert_empty checker.instance_variable_get(:@problems)
    assert_includes checker.instance_variable_get(:@notes).join, "单文件条目"
  end

  def test_unrelated_scope_has_no_findings
    checker = checker_for(["docs/design/proposals/"])
    assert_empty checker.instance_variable_get(:@problems)
    assert_empty checker.instance_variable_get(:@notes)
  end
end
