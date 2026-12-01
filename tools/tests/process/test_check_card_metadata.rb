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
