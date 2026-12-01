# frozen_string_literal: true

# scope 两类条目语义测试（#381 第 1 条）：目录前缀条目按前缀包含，单文件
# 条目按精确匹配；目录条目既有行为回归（src/ vs src/bus/ 冲突、
# src/bus/ vs src/keys/ 不冲突）。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class ScopeTwoClassSemanticsTest < Minitest::Test
  def scope
    SebasAgents::Policy::Scope
  end

  # 验收①：两类归一结果可区分（文件不带尾 /，目录保留尾 /）。
  def test_normalize_distinguishes_file_entry_from_directory_entry
    assert_equal ["tools/tests/process/test_x.rb"],
      scope.normalize(["tools/tests/process/test_x.rb"], issue_number: 1)
    assert_equal ["tools/tests/"], scope.normalize(["tools/tests/"], issue_number: 1)
  end

  # 验收②：单文件条目对自身放行、对同目录其他文件判越界。
  def test_file_entry_covers_itself_but_not_sibling
    assert_nil scope.violations(["tools/setup_process_labels.rb"],
      ["tools/setup_process_labels.rb"])
    refute_nil scope.violations(["tools/other.rb"],
      ["tools/setup_process_labels.rb"])
  end

  # 文件×目录：文件落在目录条目内即冲突（双向）。
  def test_file_conflicts_with_its_directory_entry
    assert scope.conflict?(
      scope.normalize(["tools/tests/process/test_x.rb"]),
      scope.normalize(["tools/tests/"]))
    assert scope.conflict?(
      scope.normalize(["tools/tests/"]),
      scope.normalize(["tools/tests/process/test_x.rb"]))
  end

  # 目录条目回归：前缀互含仍冲突，不相交不冲突。
  def test_directory_entries_keep_prefix_containment_semantics
    assert scope.conflict?(scope.normalize(["src/"]), scope.normalize(["src/bus/"]))
    refute scope.conflict?(scope.normalize(["src/bus/"]), scope.normalize(["src/keys/"]))
  end

  # 文件×文件：不同文件不冲突（同目录不同文件可共存，两卡可并行）。
  def test_two_distinct_file_entries_do_not_conflict
    refute scope.conflict?(
      scope.normalize(["tools/setup_process_labels.rb"]),
      scope.normalize(["tools/tests/process/test_setup_process_labels.rb"]))
  end

  # 越界检测对文件条目走同一 covers? 判定（重命名原路径同样检查）。
  def test_violations_use_file_entry_exact_match
    assert_nil scope.violations(
      [{"filename" => "tools/setup_process_labels.rb"}],
      ["tools/setup_process_labels.rb"])
    violation = scope.violations(
      [{"filename" => "tools/setup_process_labels.rb", "previous_filename" => "tools/old.rb"}],
      ["tools/setup_process_labels.rb"])
    assert_includes violation, "tools/old.rb"
  end
end
