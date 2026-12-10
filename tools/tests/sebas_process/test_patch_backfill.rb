# frozen_string_literal: true

# `fetch_pr_details` 的 patch 回退（#665）。
#
# 契约：patch 缺失 → 用 base/head 内容重建；内容取不到 → 保持 nil，让
# PathChecks 继续 fail-closed。恢复「本来可核验」的 PR 是本卡唯一目标，
# 不允许顺手把无法核验的改动放行。

require "base64"

require_relative "../support/boot"
require_relative "../../agents/lib/sebas_agents"

class PatchBackfillTest < Minitest::Test
  # 只实现 contents 端点：按 `?ref=` 返回对应版本的 base64 内容。
  class ContentRunner
    def initialize(contents, failures: [])
      @contents = contents
      @failures = failures
      @calls = []
    end

    attr_reader :calls

    def json!(*argv)
      @calls << argv
      url = argv[2].to_s
      ref = url[/ref=([^&]+)/, 1].to_s
      raise SebasAgents::CommandError.new("not found", command: argv) if @failures.include?(ref)

      # `--jq .content` 的真实输出是 JSON 字符串，不是对象。
      "#{Base64.strict_encode64(@contents.fetch(ref))}\n"
    end
  end

  def gateway(runner)
    SebasAgents::GithubGateway.new(runner, repo: "ShiningRay/sebas")
  end

  def file(name, patch: nil)
    { "filename" => name, "status" => "modified", "patch" => patch }
  end

  def test_backfills_missing_patch_from_base_and_head
    runner = ContentRunner.new({ "b1" => "旧行\n", "h1" => "新行\n" })
    files = [file("CHANGELOG.md"), file("docs/a.md", patch: "+已有 diff\n")]

    result = gateway(runner).send(:backfill_patches, files, base_sha: "b1", head_sha: "h1")

    assert_includes result[0]["patch"], "+新行"
    assert_includes result[0]["patch"], "-旧行"
    assert_equal "+已有 diff\n", result[1]["patch"], "已有 patch 的文件不应被覆盖"
    assert_equal 2, runner.calls.length
  end

  def test_missing_content_keeps_patch_nil_so_verification_stays_fail_closed
    runner = ContentRunner.new({}, failures: %w[b1 h1])
    files = [file("CHANGELOG.md")]

    result = gateway(runner).send(:backfill_patches, files, base_sha: "b1", head_sha: "h1")

    assert_nil result[0]["patch"]
  end

  def test_one_side_absent_still_rebuilds
    runner = ContentRunner.new({ "h1" => "新文件\n" }, failures: %w[b1])
    files = [{ "filename" => "docs/new.md", "status" => "added", "patch" => nil }]

    result = gateway(runner).send(:backfill_patches, files, base_sha: "b1", head_sha: "h1")

    assert_includes result[0]["patch"], "+新文件"
  end
end
