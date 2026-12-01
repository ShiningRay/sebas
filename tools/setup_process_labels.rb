#!/usr/bin/env ruby
# frozen_string_literal: true

# 创建 docs/design/process/implementer-loop.md §2.2 约定的流程标签。
# 幂等：已存在的标签会被跳过。
#
# 用法：ruby tools/setup_process_labels.rb [--apply]
require "json"
require "open3"

REPO = ENV["SEBAS_REPO"] || "ShiningRay/sebas"

LABELS = [
  # 认领锁已改为 issue status=In progress；标签只保留暂停与元数据两类。
  ["needs:human", "D93F0B", "等待人工决策；Maintainer 处理后加 agent:resume"],
  ["agent:resume", "1D76DB", "Maintainer 已解决暂停事项并允许恢复"],
  ["metadata:invalid", "B60205", "元数据缺失或矛盾，禁止自动开工"],
  # Lesson 经验档案（M5.5-WP1 #369，lesson-experience-archive.md §2/§7）：
  # 身份标签 lesson 配合 kind:manual 实现「不入选卡、不可 claim」零代码改动；
  # 三个状态标签由人工晋升流转，正文不重复维护状态。
  ["lesson", "5319E7", "Lesson 经验档案：可执行规则一条 + 独立案例证据（配合 kind:manual，不入选卡）"],
  ["lesson:codified", "0E8A16", "Lesson 已由规则 PR 固化，正文链接最近一次规则 PR"],
  ["lesson:revised", "DBA832", "Lesson 原规则被修订，保留历史"],
  ["lesson:retired", "C0C0C0", "Lesson 规则失效，不再适用"]
].freeze

# gh label 没有 view 子命令，也只有一个 list 命令带数量上限。
# 直接走 REST 查询单个标签（URL 中冒号需编码）。
def label_exists?(name)
  path = "repos/#{REPO}/labels/#{name.gsub(":", "%3A").gsub(" ", "%20")}"
  _out, err, status = Open3.capture3("gh", "api", path)
  return true if status.success?

  # 404 = 标签不存在；其余错误必须暴露，不能当成"缺失"后盲目创建。
  raise "查询标签 #{name} 失败：#{err.strip}" unless err.include?("404") || err.include?("Not Found")

  false
end

def existing
  LABELS.select { |name, _, _| label_exists?(name) }.map(&:first)
end

apply = ARGV.include?("--apply")
present = existing
missing = LABELS.reject { |name, _, _| present.include?(name) }

if missing.empty?
  puts "全部流程标签已存在（#{LABELS.length} 个）"
  exit 0
end

missing.each do |name, color, description|
  if apply
    _out, err, status = Open3.capture3("gh", "label", "create", name,
      "--repo", REPO, "--color", color, "--description", description)
    raise "创建 #{name} 失败：#{err.strip}" unless status.success?

    puts "已创建 #{name}"
  else
    puts "将创建 #{name}（#{color}）"
  end
end

exit 0
