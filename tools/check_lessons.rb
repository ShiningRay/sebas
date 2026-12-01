#!/usr/bin/env ruby
# frozen_string_literal: true

# Lesson 只读索引的校验/再生（M5.5-WP2 #370，lesson-experience-archive.md §3）。
#
# 默认 dry-run：只校验并打印发现；--apply 才回写 LESSONS.md（索引是派生物，
# 冲突以 GitHub 为准重建）。
#
# 校验项：
#   1. 带 `lesson` 标签的 open/closed issue 全量入索引，状态从标签派生；
#   2. `lesson:codified` 条目必须有可解析的规则链接（正文「规则链接」字段
#      指向存在的 PR 或 commit）；
#   3. 不复制规则正文，不承载状态。
#
# 用法：ruby tools/check_lessons.rb [--apply]
require "json"
require "open3"

REPO = ENV.fetch("SEBAS_REPO", "ShiningRay/sebas")
INDEX_PATH = File.expand_path("../LESSONS.md", __dir__)
STATE_LABELS = %w[lesson lesson:codified lesson:revised lesson:retired].freeze

def gh_json(args)
  out, err, status = Open3.capture3("gh", *args)
  raise "gh #{args.first} 失败：#{err.strip}" unless status.success?

  # Windows 默认外码可能为 GBK：gh 输出恒为 UTF-8，强制标记后再解析
  # （否则中文标题/正则锚点变成乱码字节，#388 实测）。
  JSON.parse(out.force_encoding("UTF-8"))
end

def lesson_issues
  issues = gh_json(["issue", "list", "--repo", REPO, "--state", "all",
    "--limit", "1000", "--json", "number,title,labels,updatedAt,body"])
  issues.select { |issue| (issue["labels"].map { |l| l["name"] } & STATE_LABELS).any? }
end

def rule_link(body)
  return nil if body.nil?

  # gh issue list 的 body 恒为 CRLF（gh api 为 LF）——归一后匹配，否则
  # 空行 \r\n\r\n 会让 [^\n]*?\n+ 断在第二个 \n 上（#388 实测）。
  body = body.gsub("\r\n", "\n")
  # 链接捕获排除半角与全角右括号（正文里链接后常跟中文全角括号说明，#388）
  match = body.match(/### 规则链接[^\n]*\n+[^\n]*?(https:\/\/github\.com\/[^\s)）]+)/)
  match&.[](1)
end

def link_resolvable?(link)
  if (pr = link.match(%r{/pull/(\d+)}))
    out, _err, status = Open3.capture3("gh", "api", "repos/#{REPO}/pulls/#{pr[1]}")
    return status.success?
  end
  return false unless (issue = link.match(%r{/issues/(\d+)}))

  _out, _err, status = Open3.capture3("gh", "api", "repos/#{REPO}/issues/#{issue[1]}")
  status.success?
end

def state_of(labels)
  # gh 返回哈希数组、调用方可能传字符串数组——统一归一为名称后比对（#388）
  names = labels.map { |l| l.is_a?(Hash) ? l["name"] : l }
  case names
  when ->(l) { l.include?("lesson:codified") } then "lesson:codified"
  when ->(l) { l.include?("lesson:revised") } then "lesson:revised"
  when ->(l) { l.include?("lesson:retired") } then "lesson:retired"
  else "lesson"
  end
end

# 索引表构建（纯函数，离线可测）：rows → LESSONS.md 表格行。
def build_index_table(rows)
  table = ["# LESSONS.md — Lesson 经验档案索引", "",
    "> 只读索引（M5.5-WP2，[lessons.md](docs/design/process/lessons.md) §4）：状态只从",
    "> GitHub 标签派生，不复制规则正文；当前有效规则以各条目正文挂的规则 PR 为准。",
    "> 重建：`ruby tools/check_lessons.rb --apply`。", "",
    "| Lesson | 状态 | 规则链接 | 最近更新 |",
    "|---|---|---|---|"]
  rows.each do |row|
    title = "[##{row[:number]} #{row[:title].gsub("[lesson] ", "")}](https://github.com/#{REPO}/issues/#{row[:number]})"
    table << "| #{title} | `#{row[:state]}` | #{row[:link] ? "[规则 PR](#{row[:link]})" : "—"} | #{row[:updated]} |"
  end
  table << ""
  table
end

if $PROGRAM_NAME == __FILE__
  issues = lesson_issues
  problems = []
  rows = issues.map do |issue|
    labels = issue["labels"].map { |l| l["name"] } # gh 返回哈希数组，state_of 按名比对
    state = state_of(labels)
    link = rule_link(issue["body"])
    if state == "lesson:codified" && (link.nil? || !link_resolvable?(link))
      problems << "###{issue["number"]}（lesson:codified）规则链接缺失或不可解析"
    end
    {
      number: issue["number"],
      title: issue["title"],
      state: state,
      link: link,
      updated: (issue["updatedAt"] || "")[0, 10]
    }
  end

  if problems.any?
    warn problems.join("\n")
    exit 1
  end

  if ARGV.include?("--apply")
    File.write(INDEX_PATH, build_index_table(rows).join("\n") + "\n")
    puts "LESSONS.md 已重建（#{rows.length} 条）"
  else
    puts "校验通过：#{rows.length} 条 Lesson，lesson:codified 规则链接均可解析；--apply 重建索引"
  end
end
