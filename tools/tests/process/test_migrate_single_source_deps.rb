# frozen_string_literal: true

# migrate_single_source_deps.rb 的 CRLF/CR 归一化与幂等性回归。

require_relative "../support/boot"
require RepoPaths.join("tools", "migrate_single_source_deps")

class MigrateSingleSourceDepsTest < Minitest::Test
  def setup
    @migrator = MigrateSingleSourceDeps.new(apply: false)
  end

  def test_extracts_and_replaces_crlf_automation_block
    body = "## 目标\r\n\r\n正文\r\n\r\n## Automation\r\n\r\n```json automation\r\n{\r\n  \"schema\": 1,\r\n  \"kind\": \"work_package\",\r\n  \"order\": [4, 2, 2],\r\n  \"depends_on\": [25],\r\n  \"external\": []\r\n}\r\n```\r\n"

    block = @migrator.send(:extract_automation, body)
    assert_equal({"schema" => 1, "kind" => "work_package", "order" => [4, 2, 2], "depends_on" => [25], "external" => []}, block)

    new_block = block.reject { |k, _| MigrateSingleSourceDeps::LEGACY_KEYS.include?(k) }
    updated = @migrator.send(:replace_automation_block, body, new_block)
    refute_nil updated
    refute_includes updated, "\r"
    assert_equal({"schema" => 1, "order" => [4, 2, 2], "external" => []}, @migrator.send(:extract_automation, updated))
  end

  def test_extracts_cr_only_automation_block
    body = "## Automation\r\r```json automation\r{\"schema\": 1, \"kind\": \"tracking\", \"order\": [4, 0, 0], \"depends_on\": [], \"external\": []}\r```\r"

    block = @migrator.send(:extract_automation, body)
    assert_equal "tracking", block["kind"]
  end

  def test_replace_returns_nil_when_multiple_blocks_present
    dup_block = "```json automation\r\n{\"schema\": 1}\r\n```\r\n"
    body = "#{dup_block}\r\n#{dup_block}"

    assert_nil @migrator.send(:replace_automation_block, body, {"schema" => 1})
  end
end
