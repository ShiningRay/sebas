# frozen_string_literal: true

# PR patch 缺失时的 diff 重建（#665）。
#
# GitHub 对大文件/长行不返回 `patch`，核验会 fail-closed 记 blocker。重建必须
# 是真 diff（逐行 +/-），而不是「全删全加」——后者会把空白改动当成实质改动，
# 让路径联动检查误报。

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class PatchRebuilderTest < Minitest::Test
  R = SebasAgents::PatchRebuilder

  def test_identical_content_yields_empty_patch
    assert_equal "", R.rebuild("same\nlines\n", "same\nlines\n", "CHANGELOG.md")
  end

  def test_rebuild_emits_real_plus_minus_lines
    patch = R.rebuild("## [0.5.0]\n旧条目\n", "## [0.5.0]\n新条目\n", "CHANGELOG.md")

    assert_includes patch, "-旧条目"
    assert_includes patch, "+新条目"
    # 未改动的行只出现在上下文里，不重复记成新增
    refute_includes patch, "+## [0.5.0]"
    assert_includes patch, "a/CHANGELOG.md"
    assert_includes patch, "b/CHANGELOG.md"
  end

  def test_added_file_diffs_against_empty_base
    patch = R.rebuild("", "第一行\n第二行\n", "docs/new.md")

    assert_includes patch, "+第一行"
    assert_includes patch, "+第二行"
  end

  def test_removed_file_diffs_against_empty_head
    patch = R.rebuild("要删的内容\n", "", "docs/gone.md")

    assert_includes patch, "-要删的内容"
  end

  def test_patch_is_scan_friendly_for_path_checks
    patch = R.rebuild("", "api_key = \"secret\"\n", "src/a.cr")
    lines = patch.each_line.select { |l| l.start_with?("+", "-") }
    substantive = lines.map { |l| l.delete_prefix("+").delete_prefix("-").strip }.reject(&:empty?)

    assert_includes substantive, "api_key = \"secret\""
  end
end
