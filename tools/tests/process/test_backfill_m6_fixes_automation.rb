# frozen_string_literal: true

# backfill_m6_fixes_automation.rb 的离线回归。
# 脚本会改线上 issue body（与 M4 回填同惯例），只测纯函数与 PLAN 形状，不打 GitHub。

require_relative "../support/boot"

class BackfillM6FixesAutomationTest < Minitest::Test
  SCRIPT = RepoPaths.join("tools", "backfill_m6_fixes_automation.rb")

  # 只加载纯函数与常量，不执行文件末尾的 PLAN 循环。
  def self.load_helpers
    source = File.read(SCRIPT, encoding: "UTF-8")
    [source,
     source[/^FENCE = (.+)$/, 1],
     source[/^def block_body.*?^end$/m],
     source[/^def new_body.*?^end$/m],
     source[/^PLAN = \{.*?^\}\.freeze/m]]
  end

  SOURCE, FENCE_SRC, BLOCK_BODY_SRC, NEW_BODY_SRC, PLAN_SRC = load_helpers
  FENCE = eval(FENCE_SRC) # rubocop:disable Security/Eval
  eval(BLOCK_BODY_SRC) # rubocop:disable Security/Eval
  eval(NEW_BODY_SRC) # rubocop:disable Security/Eval
  PLAN = eval(PLAN_SRC) # rubocop:disable Security/Eval

  def test_plan_covers_seven_cards_in_segment_10_order
    assert_equal 7, PLAN.length
    assert_equal [509, 524, 546, 508, 409, 527, 532], PLAN.keys
    orders = PLAN.values.map { |entry| entry[:order] }
    assert_equal orders, orders.uniq # order 全仓唯一
    PLAN.each do |number, entry|
      assert entry[:order][0] == 6, "##{number} 期号必须是 6"
    end
  end

  def test_tracking_cards_use_historical_shape_without_scope
    [409, 527, 532].each do |number|
      entry = PLAN.fetch(number)
      refute entry[:scope], "tracking 总卡 ##{number} 不应有 scope"
      block = block_body(entry)
      assert_includes block, '"external": []' # #92/#263 历史形状
      refute_includes block, '"scope"'
    end
  end

  def test_executable_card_block_has_scope_and_no_external_or_kind
    block = block_body(PLAN.fetch(509))
    assert_includes block, '"schema": 1'
    assert_includes block, '"order"'
    assert_includes block, '"scope"'
    refute_includes block, '"external"' # #331 单源化：可执行卡不写 external
    refute_includes block, '"kind"' # 残留 kind 会被判结构非法
  end

  def test_executable_card_scope_paths_exist_in_repo
    PLAN.each_value do |entry|
      next unless entry[:scope]

      entry[:scope].each do |path|
        full = RepoPaths.join(path)
        assert File.exist?(full) || path.end_with?("/"),
               "scope 路径不存在且非目录前缀：#{path}"
      end
    end
  end

  def test_new_body_appends_block_and_normalizes_crlf
    body = "标题\r\n\r\n正文第一段\r\n"
    updated = new_body(body, PLAN.fetch(509))
    refute_includes updated, "\r" # M4 教训①：CRLF 归一化
    assert updated.end_with?("```\n")
    assert_includes updated, "正文第一段"
    assert_equal 1, updated.scan(/```json automation/).length
  end

  def test_fence_detects_existing_block_for_idempotent_skip
    with_block = new_body("正文", PLAN.fetch(409))
    assert_match FENCE, with_block
    refute_match FENCE, "普通正文，无 automation 块"
  end

  def test_generated_block_round_trips_as_json
    block = new_body("正文", PLAN.fetch(524))
    fence = block.match(FENCE)
    assert fence, "生成的 body 必须含可匹配的 automation 块"
    parsed = JSON.parse(fence[0].gsub(/\A```json[ \t]+automation[ \t]*\r?\n/, "").sub(/```\s*\z/, ""))
    assert_equal [6, 10, 2], parsed["order"]
    assert parsed["scope"].is_a?(Array) && parsed["scope"].length > 1
  end
end
