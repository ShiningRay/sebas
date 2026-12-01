# frozen_string_literal: true

# setup_process_labels.rb 的离线测试：只测标签清单契约与幂等形状，不打 GitHub。
# M5.5-WP1 #369：lesson 四标签（身份 + 三状态）入册，verify merge --pre 的
# 「tools/ 有实质改动须带测试」由此承接。

require_relative "../support/boot"

LABELS_PATH = File.expand_path("../../setup_process_labels.rb", __dir__)

class SetupProcessLabelsTest < Minitest::Test
  def setup
    @source = File.read(LABELS_PATH)
    # 贪婪匹配到最后一个 ].freeze——每行元素自带 ]，非贪婪会截断清单；
    # 捕获的是去掉外层括号的元素序列，eval 时补回外层 []
    captured = @source[/LABELS = \[(.*)\]\.freeze/m, 1].to_s
    @labels = eval("[#{captured}]")
  rescue StandardError, SyntaxError => e
    flunk "LABELS 清单无法解析：#{e.message}"
  end

  def test_lesson_identity_and_status_labels_registered
    names = @labels.map { |row| row[0] }
    %w[lesson lesson:codified lesson:revised lesson:retired].each do |name|
      assert_includes names, name, "缺 #{name} 标签"
    end
  end

  def test_each_label_has_color_and_description
    @labels.each do |row|
      assert_equal 3, row.length, "#{row[0]} 须为 [名称, 颜色, 描述] 三元组"
      refute_empty row[1], "#{row[0]} 颜色缺失"
      refute_empty row[2], "#{row[0]} 描述缺失"
    end
  end

  def test_lesson_identity_description_mentions_kind_manual_pairing
    lesson = @labels.find { |row| row[0] == "lesson" }
    assert_includes lesson[2], "kind:manual", "身份标签描述须说明与 kind:manual 的配合（契约 §2 零代码改动口径）"
  end

  def test_status_labels_are_only_promotion_states
    names = @labels.map { |row| row[0] }.select { |n| n.start_with?("lesson:") }
    assert_equal %w[lesson:codified lesson:revised lesson:retired].sort, names.sort,
                 "状态标签闭集与 lesson-experience-archive.md §7 一致"
  end

  def test_existing_process_labels_untouched
    names = @labels.map { |row| row[0] }
    %w[needs:human agent:resume metadata:invalid].each do |name|
      assert_includes names, name
    end
  end
end
