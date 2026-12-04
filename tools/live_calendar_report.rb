#!/usr/bin/env ruby
# frozen_string_literal: true

# 把真机 round-trip 的证据文件（tmp/live-calendar/*.json）汇总成 Markdown 表格，
# 供 docs/design/review/m6-gate.md §3 直接粘贴。只读证据，不联网、不写远端。
#
# 用法：
#   ruby tools/live_calendar_report.rb                  # 打印到 stdout
#   ruby tools/live_calendar_report.rb --out report.md  # 写文件
#   SEBAS_LIVE_EVIDENCE_DIR=/tmp/ev ruby tools/live_calendar_report.rb
#
# 证据缺口按「未实测」输出，不用空白冒充通过。

require "json"
require "optparse"

REPO_ROOT = File.expand_path("..", __dir__)

CAPABILITY_FIELDS = %w[
  vevent_read_mirror
  vtodo_read_mirror
  valarm_preserve
  recurrence_master_and_exception
  recurrence_lossless_cross_platform
  incremental_cursor
  conditional_write_probe
  server_rewrite_zero_diff
  bidirectional_full_sync
  change_push_hint
  push_as_complete_changelog
].freeze

# 每家的证据文件清单（对应 spec 里的用例；capabilities 单独成表）
EXPECTED_EVIDENCE = %w[
  baseline
  incremental
  after-mutation
  rebuild
  dst-gap
  dst-gap-branch
  fall-back
  all-day
].freeze

PROVIDERS = { "google" => "Google Calendar", "graph" => "Microsoft Graph", "caldav" => "CalDAV" }.freeze

def evidence_dir
  dir = ENV["SEBAS_LIVE_EVIDENCE_DIR"].to_s
  dir = File.join(REPO_ROOT, "tmp", "live-calendar") if dir.empty?
  dir
end

def load_json(path)
  JSON.parse(File.read(path))
rescue JSON::ParserError => e
  warn "跳过无法解析的证据 #{path}: #{e.message}"
  nil
end

def collect(dir)
  rounds = Hash.new { |h, k| h[k] = {} }
  capabilities = {}

  Dir.glob(File.join(dir, "*.json")).sort.each do |path|
    data = load_json(path)
    next if data.nil?

    # 证据文件的 provider 以文件名为准（`google-baseline.json`），
    # 载荷里的 provider 只作兜底——分支类小载荷（dst-gap-branch 等）不必重复带这个字段。
    provider = data["provider"].to_s
    provider = File.basename(path, ".json").split("-").first.to_s if provider.empty?
    next unless PROVIDERS.key?(provider)

    if data.key?("capabilities")
      capabilities[provider] = data
    else
      # 文件名形如 google-baseline.json / google-dst-gap-branch.json
      name = File.basename(path, ".json").sub(/\A#{Regexp.escape(provider)}-/, "")
      rounds[provider][name] = data
    end
  end

  [rounds, capabilities]
end

def cell(value)
  return "未实测" if value.nil?

  text = value.to_s
  text.empty? ? "-" : text
end

# 证据存在但该列不适用（分支类载荷没有同步报告字段）时用「-」，
# 与「整条没有证据」的「未实测」区分开。
def present_cell(value)
  return "-" if value.nil?

  text = value.to_s
  text.empty? ? "-" : text
end

def round_table(rounds)
  lines = []
  lines << "| provider | 用例 | 集合 | 阶段 | 模式 | 结果 | 资源数 | upsert | delete | 错误数 | 采集时间 |"
  lines << "|---|---|---|---|---|---|---|---|---|---|---|"

  PROVIDERS.each do |provider, label|
    expected = rounds[provider]
    EXPECTED_EVIDENCE.each do |name|
      data = expected[name]
      if data.nil?
        lines << "| #{label} | `#{name}` | - | - | - | 未实测 | - | - | - | - | - |"
        next
      end

      resources = data["resources"]
      count = resources.is_a?(Array) ? resources.size : data["resource_count"]
      errors = data["errors"]
      error_count = errors.is_a?(Array) ? errors.size : 0
      # 分支类证据（dst-gap-branch / fall-back / all-day）没有同步报告字段，
      # 用 branch 或「已留证」标出结果，不要留成空白。
      status = data["report_status"] || data["status"] || data["branch"] || "已留证"
      lines << [
        "| #{label}",
        "`#{name}`",
        collection_cell(data["collection_id"]),
        present_cell(data["stage"]),
        present_cell(data["report_mode"] || data["mode"]),
        present_cell(status),
        present_cell(count),
        present_cell(data["upserted"]),
        present_cell(data["deleted"]),
        error_count.to_s,
        present_cell(data["generated_at"] || data["captured_at"])
      ].join(" | ") + " |"
    end
  end

  lines.join("\n")
end

# 集合 id 太长的只留首尾，避免把表格撑爆；一致性判断用原值，不看这个显示值。
def collection_cell(collection_id)
  return "**缺失**" if collection_id.to_s.strip.empty?

  text = collection_id.to_s
  return text if text.length <= 28

  "#{text[0, 14]}…#{text[-10, 10]}"
end

# 口径一致性：同一 provider 的 round-trip 证据必须来自同一个集合。
# 混用集合时各轮快照互不相干，拼在一起就是假证据——这里显式报出来，
# 返回 { provider => [collection_id, ...] } 只包含「集合数 > 1」的 provider。
def collection_conflicts(rounds, capabilities)
  conflicts = {}
  PROVIDERS.each_key do |provider|
    ids = rounds[provider].values.map { |data| data["collection_id"].to_s.strip }
    cap = capabilities[provider]
    ids << cap["collection_id"].to_s.strip if cap
    ids = ids.reject(&:empty?).uniq
    conflicts[provider] = ids if ids.size > 1
  end
  conflicts
end

def capability_table(capabilities)
  lines = []
  header = ["| provider | 集合 |"] + CAPABILITY_FIELDS.map { |f| " #{f} |" }
  lines << header.join(" ")
  lines << "|" + "---|" * (CAPABILITY_FIELDS.size + 2)

  PROVIDERS.each do |provider, label|
    data = capabilities[provider]
    if data.nil?
      cells = CAPABILITY_FIELDS.map { "未实测" }
      lines << "| #{label} | - | #{cells.join(' | ')} |"
      next
    end

    matrix = data["capabilities"] || {}
    cells = CAPABILITY_FIELDS.map { |field| cell(matrix[field] || "未产出") }
    lines << "| #{label} | `#{data['collection_id']}` | #{cells.join(' | ')} |"
  end

  lines.join("\n")
end

options = {}
OptionParser.new do |parser|
  parser.banner = "用法: ruby tools/live_calendar_report.rb [--out FILE]"
  parser.on("--out FILE", "写入文件而不是 stdout") { |value| options[:out] = value }
end.parse!

dir = evidence_dir
unless Dir.exist?(dir)
  abort("证据目录不存在：#{dir}（先跑真机用例，或设置 SEBAS_LIVE_EVIDENCE_DIR）")
end

rounds, capabilities = collect(dir)
# 分子只数 EXPECTED_EVIDENCE 里的用例：`cancel-verdict`/`todo-verdict` 这类辅助载荷
# 是结论备注而不是独立用例，把它们算进分子会让「x/24」虚高。
present = rounds.values.sum { |h| h.keys.count { |name| EXPECTED_EVIDENCE.include?(name) } }
total = EXPECTED_EVIDENCE.size * PROVIDERS.size
conflicts = collection_conflicts(rounds, capabilities)

conflict_block =
  if conflicts.empty?
    "> 口径一致性：各 provider 的 round-trip 证据均来自同一集合。"
  else
    rows = conflicts.map do |provider, ids|
      label = PROVIDERS[provider]
      "> - **#{label}** 的证据来自 #{ids.size} 个不同集合：#{ids.map { |id| "`#{id}`" }.join('、')}"
    end
    (["> :warning: **口径不一致，本表不能作为验收证据**：同一 provider 的各轮必须跑在同一个集合上，",
      "> 混用集合时各轮快照互不相干，拼在一起不构成一次 round-trip。"] + rows).join("\n")
  end

report = <<~MARKDOWN
  ### 真机 round-trip 证据汇总

  证据目录：`#{dir}`（#{present}/#{total} 个用例有证据）

  #{conflict_block}

  #{round_table(rounds)}

  ### 能力矩阵

  #{capability_table(capabilities)}

  > 本表由 `ruby tools/live_calendar_report.rb` 从证据文件生成；
  > 「未实测」表示没有对应证据文件，不代表该项通过。
MARKDOWN

if options[:out]
  File.write(options[:out], report)
  puts "写入 #{options[:out]}（#{present}/#{total} 个用例有证据）"
else
  puts report
end

# 口径不一致时以非零退出，避免被脚本当作「已生成合格证据」继续往下走。
abort("口径不一致：#{conflicts.keys.join(', ')} 的证据混用了多个集合，不能作为验收证据") unless conflicts.empty?
