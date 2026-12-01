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

  # #390 实测的误报回归：域目录条目（tools/tests/sebas_process/）门禁认它，
  # 旧实现只试根下 "tools/tests/x_test.rb" 会判成未覆盖。
  def test_tools_domain_directory_counts_as_test_coverage
    checker = checker_for(["tools/agents/lib/", "tools/tests/sebas_process/"])
    assert_empty checker.instance_variable_get(:@problems),
      "域目录 tools/tests/<域>/ 必须算覆盖（门禁正则认 tools/tests/<一层域>/test_*.rb）"
  end

  # legacy 形态（tools/test_*.rb）同样被门禁认可。
  def test_tools_legacy_root_test_file_counts
    checker = checker_for(["tools/agents/lib/", "tools/test_x.rb"])
    assert_empty checker.instance_variable_get(:@problems)
  end

  # 源代码目录不算测试覆盖——否则「覆盖 tools/」就等于「覆盖测试」，规则失效。
  def test_tools_source_directory_is_not_test_coverage
    checker = checker_for(["tools/agents/lib/"])
    assert_includes checker.instance_variable_get(:@problems).join, "tools/tests/"
  end

  # 建议必须可直接粘贴（#384 三轮改进）：输出完整 scope 数组，且不重复追加。
  def test_scope_suggestion_is_pasteable_and_not_duplicated
    checker = CheckCardMetadata.new(1)
    checker.instance_variable_set(:@problems, [])
    checker.instance_variable_set(:@notes, [])
    checker.send(:check_scope_coverage, {"scope" => ["tools/agents/lib/"]})
    message = checker.instance_variable_get(:@problems).join
    suggestion = message[/可粘贴：(\[.*?\])/, 1]
    refute_nil suggestion, "问题消息必须带可粘贴建议"
    parsed = JSON.parse(suggestion)
    assert_includes parsed, "tools/agents/lib/"
    assert_includes parsed, "tools/tests/"
    assert_equal parsed.uniq, parsed, "建议里不得出现重复条目"

    # 已有该前缀时不再重复追加
    assert_equal JSON.parse('["tools/tests/"]'),
      JSON.parse(checker.send(:scope_suggestion, ["tools/tests/"], "tools/tests/"))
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

# 接线回归（#381 第 2 条）：覆盖性校验必须能从主入口 run 触发。
# 上面的用例直接 send 私有方法，只能证明「规则算得对」，不能证明「规则会被调用」——
# 首版交付正是栽在这里：check_scope_coverage 定义了却没人调，全量测试仍然全绿。
# 本类只走公开入口 run，网络面用单例方法替身（不访问 GitHub）。
class CheckCardMetadataScopeCoverageWiringTest < Minitest::Test
  def run_checker(scope, labels: [], edges: [])
    body = +"```json automation\n"
    body << JSON.generate({"schema" => 1, "order" => [5, 0, 1], "scope" => scope})
    body << "\n```\n"
    checker = CheckCardMetadata.new(1)
    checker.define_singleton_method(:gh_json) do |args|
      path = Array(args).join(" ")
      case path
      when %r{/issues/1\z}
        {"labels" => labels.map { |name| {"name" => name} }, "body" => body, "type" => {"name" => "Feature"}}
      when %r{/labels\?}
        labels.map { |name| {"name" => name} }
      when %r{dependencies/blocked_by}
        edges
      else
        raise "意外请求：#{path}"
      end
    end
    out, = capture_io { checker.run }
    [checker, out]
  end

  def test_run_reports_src_without_spec
    checker, out = run_checker(["src/orchestration/"])
    problems = checker.instance_variable_get(:@problems)
    refute_empty problems, "主入口必须执行覆盖性校验，否则 #381 第 2 条是死代码"
    assert_includes problems.join, "spec/"
    assert_includes out, "spec/"
  end

  def test_run_reports_tools_code_without_tools_tests
    checker, = run_checker(["tools/app.rb"])
    assert_includes checker.instance_variable_get(:@problems).join, "tools/tests/"
  end

  def test_run_passes_when_coverage_complete
    checker, = run_checker(["src/orchestration/", "spec/orchestration/", "docs/design/spec/"])
    assert_empty checker.instance_variable_get(:@problems)
  end

  # 非法 scope 由 check_shape 记为 problem；覆盖性校验不得因 normalize 上抛
  # InvalidPlan 把整次自检变成异常栈（问题清单要可读、退出码要稳定）。
  def test_run_survives_illegal_scope
    checker = CheckCardMetadata.new(1)
    body = +"```json automation\n"
    body << JSON.generate({"schema" => 1, "order" => [5, 0, 1], "scope" => []})
    body << "\n```\n"
    checker.define_singleton_method(:gh_json) do |args|
      path = Array(args).join(" ")
      case path
      when %r{/issues/1\z} then {"labels" => [], "body" => body, "type" => {"name" => "Feature"}}
      when %r{/labels\?} then []
      when %r{dependencies/blocked_by} then []
      else raise "意外请求：#{path}"
      end
    end
    out, = capture_io { checker.run }
    problems = checker.instance_variable_get(:@problems)
    assert_includes problems.join, "automation.scope 非法"
    assert_includes out, "problems"
  end
end
