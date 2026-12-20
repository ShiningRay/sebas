# frozen_string_literal: true

# check_lessons.rb 的离线测试（#370）：规则链接解析、状态派生优先级与索引表
# 构建为纯函数，不打 GitHub。主入口经 $PROGRAM_NAME 守卫，load 不触发 IO。

require_relative "../support/boot"

load File.expand_path("../../check_lessons.rb", __dir__)

class CheckLessonsTest < Minitest::Test
  def test_rule_link_parses_rule_link_section
    body = "### 当前结论\nX\n\n### 规则链接（最近一次规则 PR）\n\n试点期暂无固化 PR。\n"
    assert_nil rule_link(body)

    body_with_link = "### 规则链接（最近一次规则 PR）\n\n见 https://github.com/ShiningRay/sebas/pull/382 固化。\n"
    assert_equal "https://github.com/ShiningRay/sebas/pull/382", rule_link(body_with_link)
  end

  def test_state_of_prefers_codified_over_bare_lesson
    assert_equal "lesson", state_of(["lesson", "kind:manual"])
    assert_equal "lesson:codified", state_of(["lesson", "lesson:codified"])
    assert_equal "lesson:revised", state_of(["lesson:revised"])
    assert_equal "lesson:retired", state_of(["lesson:retired"])
  end

  def test_index_table_uses_derived_state_and_strips_template_prefix
    rows = [{
      number: 379,
      title: "[lesson] Crystal 正则字面量插值剥反斜杠：字符类数字段用 0-9 区间",
      state: "lesson",
      link: nil,
      updated: "2026-11-30"
    }]
    table = build_index_table(rows)
    assert_includes table[8], "[#379 Crystal 正则字面量插值剥反斜杠：字符类数字段用 0-9 区间]"
    assert_includes table[8], "`lesson`"
    assert_includes table[8], "— "   # 无规则链接列占位
    assert_includes table[8], "2026-11-30"
  end

  def test_index_table_links_rule_pr_when_present
    rows = [{
      number: 380,
      title: "示例",
      state: "lesson:codified",
      link: "https://github.com/ShiningRay/sebas/pull/382",
      updated: "2026-12-01"
    }]
    table = build_index_table(rows)
    assert_includes table[8], "[规则 PR](https://github.com/ShiningRay/sebas/pull/382)"
    assert_includes table[8], "`lesson:codified`"
  end

  # #388 回归：gh issue list 的 body 恒为 CRLF——空行 \r\n\r\n 会让
  # [^\n]*?\n+ 断在第二个 \n，规则链接解析不出。
  def test_rule_link_handles_crlf_body
    body = "### 规则链接（最近一次规则 PR）\r\n\r\n规则 PR：[#387](https://github.com/ShiningRay/sebas/pull/387)（示例）。\r\n"
    assert_equal "https://github.com/ShiningRay/sebas/pull/387", rule_link(body)
  end

  # #388 回归：gh 返回的 labels 是哈希数组，state_of 必须按 name 归一后比对。
  def test_state_of_with_gh_hash_labels
    labels = [{ "name" => "lesson" }, { "name" => "lesson:codified" }]
    assert_equal "lesson:codified", state_of(labels)
    assert_equal "lesson", state_of([{ "name" => "lesson" }])
  end

  def test_index_table_does_not_copy_rule_body
    rows = [{ number: 1, title: "t", state: "lesson", link: nil, updated: "2026-01-01" }]
    table = build_index_table(rows).join("\n") + "\n"
    # 索引只承载标题/状态/链接/更新时间，不复制正文
    assert_equal 9, table.lines.length
    refute table.end_with?("\n\n"), "索引只保留单个末尾换行，避免 --apply 产生空白行伪差异"
  end
end
