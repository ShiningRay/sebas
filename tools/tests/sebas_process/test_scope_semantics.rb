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

  # 目录条目回归：前缀互含仍冲突，不相交不冲突。顶层整目录里只有 `docs/`
  # 非独占（见后面的用例）；`src/`、`spec/` 仍独占子目录。
  def test_directory_entries_keep_prefix_containment_semantics
    assert scope.conflict?(scope.normalize(["src/bus/"]), scope.normalize(["src/bus/"]))
    refute scope.conflict?(scope.normalize(["src/bus/"]), scope.normalize(["src/keys/"]))
    assert scope.conflict?(scope.normalize(["src/"]), scope.normalize(["src/bus/x.cr"]))
  end

  # 验收①（#509）：整目录声明仍按前缀包含判冲突（在途卡可能真改到子目录里的
  # 文件，预算宁可从保守），但 reason 必须把「这是整目录声明、建议收窄」说清楚，
  # 而不是只丢一句「重叠」让人无从下手。
  def test_broad_lease_still_conflicts_but_reason_suggests_narrowing
    reason, other = scope.blocking_lease(
      scope.normalize(["spec/admin/"]),
      [{issue: 412, scope: scope.normalize(["spec/"])}])
    assert_equal 412, other
    assert_includes reason, "重叠"
    assert_includes reason, "整目录声明"
    assert_includes reason, "建议收窄"
    assert_includes reason, "`spec/`"
  end

  # 非独占前缀（#509）：`docs/` 两侧都声明时不串行（文档撞车只是文本冲突，
  # 与 CHANGELOG.md 同口径）；代码目录仍按前缀包含判冲突。
  def test_docs_scope_is_not_exclusive
    refute scope.conflict?(scope.normalize(["docs/"]), scope.normalize(["docs/"]))
    refute scope.conflict?(scope.normalize(["docs/design/spec/"]), scope.normalize(["docs/"]))
    assert scope.conflict?(scope.normalize(["spec/"]), scope.normalize(["spec/admin/"]))
  end

  # 相邻子目录粒度（#509 验收）：同级子目录与无关子目录都不冲突，只有真正
  # 前缀包含才算撞车。
  def test_adjacent_subdirectory_scopes_do_not_conflict
    assert_nil scope.blocking_lease(
      scope.normalize(["spec/orchestration/fork/"]),
      [{issue: 412, scope: scope.normalize(["spec/admin/"])}])
    reason, other = scope.blocking_lease(
      scope.normalize(["spec/admin/"]),
      [{issue: 412, scope: scope.normalize(["spec/admin/gateway/"])}])
    refute_nil reason
    assert_equal 412, other
    assert_includes reason, "spec/admin/gateway/"
  end

  # 验收②（#509）：缺 scope 的候选要给出「补哪个 scope」的可执行建议，
  # 建议来自正文反引号里的真实改动面（只作提示，不写回 automation）。
  def test_missing_scope_lease_reason_carries_suggested_scope
    suggestion = scope.suggested_scope(<<~BODY)
      改动面：`src/orchestration/calendar/sync_engine.cr:339-340`、`spec/admin/gateway/`、
      `docs/design/spec/09-admin-protocol.md`。`model=revoked / status=revoked` 不是路径。
    BODY
    assert_equal ["src/orchestration/calendar/sync_engine.cr", "spec/admin/gateway/",
      "docs/design/spec/09-admin-protocol.md"], suggestion

    reason, other = scope.blocking_lease(nil, [{issue: 412, scope: ["src/"]}],
      suggestion: suggestion)
    assert_equal 412, other
    assert_includes reason, "缺 scope"
    assert_includes reason, "建议补 scope"
    assert_includes reason, "`src/orchestration/calendar/sync_engine.cr`"
    assert_includes reason, "`spec/admin/gateway/`"
  end

  # 建议提取的边界：URL（带 scheme 与裸域名）、句子片段、`~`/绝对路径、锚点尾缀
  # 都不是 scope；正文没有路径时退回「建议人工补 scope」，而不是给一句空提示。
  def test_suggested_scope_rejects_urls_and_prose_fragments
    body = "见 https://github.com/ShiningRay/sebas/pull/548 与 `sync_state='revoked'`"
    assert_equal [], scope.suggested_scope(body)

    bare_host = "对比 `github.com/ShiningRay/sebas`，改 `~/src/x.rb`、`src//x.rb`，" \
                "真路径是 `docs/design/spec/09-admin-protocol.md#L1-L5`"
    assert_equal ["docs/design/spec/09-admin-protocol.md"], scope.suggested_scope(bare_host)

    # 非法 UTF-8 正文不炸（离线快照/导入路径能构造出来）。
    assert_equal [], scope.suggested_scope("bad \xFF `src/x.rb`".dup.force_encoding("UTF-8"))

    assert_nil scope.suggestion_hint([])
    reason, = scope.blocking_lease(nil, [{issue: 412, scope: ["src/"]}], suggestion: [])
    assert_includes reason, "建议人工补 scope"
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
