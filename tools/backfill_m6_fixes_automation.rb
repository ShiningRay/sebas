#!/usr/bin/env ruby
# frozen_string_literal: true

# 为 M6 期末 4 张可执行卡 + 3 张 tracking 总卡补齐 Automation 块（新形态，#331）。
#
# 背景：M6.0–M6.9 交付后，milestone 4 只剩 4 张可执行卡（#509/#524/#546/#508）
# 与 3 张总卡（#409/#527/#532）缺块，next 永远 blocked「元数据未补齐」。
# 维持 M4（tools/backfill_m4_automation.rb）/M5 回填惯例：PLAN 硬编码、
# 默认 dry-run、写后回读校验。与 M4 的差异（#331 单源化）：
#   - 块只含 schema/order/scope（external 空数组仅 tracking 总卡按 #92/#263
#     历史形状保留）；depends_on / kind 字段残留会被判结构非法，禁止写出；
#   - 依赖只认原生 blocked_by，本批卡无前置，不写任何依赖边；
#   - 正文 #N 引用不参与调度，无需改写正文（仅 CRLF 归一化，M4 教训①）。
#
# 用法：ruby tools/backfill_m6_fixes_automation.rb [--apply]
# 默认 dry-run，只打印将要写入的内容。
require "json"
require "open3"
require "tmpdir"

REPO = ENV["SEBAS_REPO"] || "ShiningRay/sebas"
APPLY = ARGV.include?("--apply")

# order: [期号, 阶段号, WP 号]（字典序即选卡先后）。M6 段号 0–9 已被
# M6.0–M6.9 用尽，收尾修复批取段 10（Maintainer 2026-12-05 裁决）。
# WP 号 = 建议执行序：#509 先修并行预算（其余卡并行受益），
# #524 产品 bug 次之，#546 门禁噪声，#508 工具链收尾（裁决：tools/ 方案）。
PLAN = {
  509 => {
    order: [6, 10, 1],
    scope: ["tools/agents/lib/sebas_agents/policy/scope.rb",
            "tools/agents/lib/sebas_agents/cli.rb",
            "tools/agents/lib/sebas_agents/model.rb",
            "tools/tests/sebas_process/"]
  },
  524 => {
    order: [6, 10, 2],
    scope: ["src/orchestration/calendar/", "src/platform/store/", "src/admin/",
            "spec/orchestration/", "spec/platform/", "spec/admin/"]
  },
  546 => {
    order: [6, 10, 3],
    scope: ["spec/plugins/", "src/plugins/"]
  },
  508 => {
    order: [6, 10, 4],
    scope: ["tools/agents/lib/sebas_agents/merge_queue.rb",
            "tools/tests/sebas_process/"]
  },
  # tracking 总卡：无 scope，形状照 #92/#263（schema+order+external:[]）
  409 => {order: [6, 7]},
  527 => {order: [6, 8]},
  532 => {order: [6, 9]}
}.freeze

FENCE = /^```json[ \t]+automation[ \t]*\r?\n.*?^```[ \t]*\r?\n?/m

def gh(*args)
  attempts = 0
  begin
    attempts += 1
    out, err, status = Open3.capture3("gh", *args)
    raise "gh #{args.join(" ")} 失败：#{err.strip}" unless status.success?

    out
  rescue RuntimeError => e
    # 瞬时网络错误（EOF / 502）重试两次；其余错误直接抛出（M4 教训）。
    raise unless e.message.match?(/EOF|502|503|timed out/i) && attempts < 3

    sleep 2
    retry
  end
end

def fetch_issue(number)
  JSON.parse(gh("api", "repos/#{REPO}/issues/#{number}"))
end

def block_body(entry)
  fields = {schema: 1, order: entry[:order]}
  fields[:scope] = entry[:scope] if entry[:scope]
  fields[:external] = [] unless entry[:scope] # tracking 总卡历史形状（#92/#263）
  JSON.pretty_generate(fields)
end

def new_body(body, entry)
  # M4 教训①：先归一化 CRLF，再在末尾追加块；幂等由「已有块即中止」保证。
  normalized = body.gsub(/\r\n?/, "\n")
  "#{normalized.chomp}\n\n```json automation\n#{block_body(entry)}\n```\n"
end

failures = []
PLAN.each do |number, entry|
  issue = fetch_issue(number)
  body = issue["body"].to_s

  if body.match?(FENCE)
    failures << "##{number} 已有 Automation 块，跳过（幂等保护，禁止盲写）"
    next
  end
  unless issue["milestone"] && issue["milestone"]["number"] == 4
    failures << "##{number} 不在 milestone 4，跳过"
    next
  end

  updated = new_body(body, entry)

  if APPLY
    Dir.mktmpdir("backfill_m6_") do |dir|
      path = File.join(dir, "body.md")
      File.write(path, updated)
      gh("issue", "edit", number.to_s, "--repo", REPO, "--body-file", path)
    end

    # M4 教训③：写入 200 ≠ 生效，必须回读比对全文与块。
    reread = fetch_issue(number)["body"].to_s.gsub(/\r\n?/, "\n")
    block = reread.match(FENCE)
    parsed = block && JSON.parse(block[0].gsub(/\A```json[ \t]+automation[ \t]*\r?\n/, "").sub(/```\s*\z/, ""))
    if reread == updated && parsed && parsed["order"] == entry[:order]
      puts "##{number} 写入并回读一致 order=#{entry[:order].inspect} scope=#{entry[:scope].inspect}"
    else
      failures << "##{number} 回读不一致或块解析失败，需人工核对"
    end
  else
    puts "== ##{number} #{issue["title"].to_s[0, 40]}"
    puts block_body(entry)
  end
rescue RuntimeError => e
  failures << "##{number} #{e.message}"
end

if failures.empty?
  puts APPLY ? "全部写入并回读验证通过（#{PLAN.size} 张）" : "dry-run 完成（#{PLAN.size} 张），--apply 实际写入"
else
  warn failures.map { |line| "失败：#{line}" }.join("\n")
  exit 1
end
