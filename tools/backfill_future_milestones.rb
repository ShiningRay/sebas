#!/usr/bin/env ruby
# frozen_string_literal: true

# 后续期欠账清偿（#315 / WP #332）：为 M6/M7/M8 存量卡补齐新形态元数据
# （Automation order + kind label + 原生 blocked_by 必要边）。
#
# 边的唯一来源是各卡正文「依赖」节显式声明的「依赖卡：#N」——不发明边；
# 外部条件（E.1#9 真实测试账户等）不建卡、不伪造边，留在 risks.md 人读。
# 期父卡用 kind:tracking，不被选为实现。
#
# fail-closed：写边走 dependencies 专用端点并回读；不一致即失败；
# Automation 写入后回读（无 depends_on/kind、order/external 与目标一致）。
#
# 用法：ruby tools/backfill_future_milestones.rb [--apply]

require "json"
require "open3"

class BackfillFutureMilestones
  REPO = ENV.fetch("SEBAS_REPO", "ShiningRay/sebas")

  # number => [kind, order, deps]（deps = 正文「依赖卡：」显式声明的编号；
  # #86 的外部条件 E.1#9 不建边，见 risks.md E.1-9）。
  CARDS = {
    78 => ["work_package", [6, 0, 1], [91]],
    79 => ["work_package", [6, 1, 1], [65, 78]],
    80 => ["work_package", [6, 1, 2], [79]],
    81 => ["work_package", [6, 2, 1], [80]],
    82 => ["work_package", [6, 2, 2], [80]],
    83 => ["work_package", [6, 2, 3], [80]],
    84 => ["work_package", [6, 3, 1], [81, 82, 83]],
    85 => ["work_package", [6, 3, 2], [84]],
    86 => ["work_package", [6, 4, 1], [85, 270]],
    92 => ["tracking", [6, 0, 0], []],
    87 => ["work_package", [7, 0, 1], [92]],
    88 => ["work_package", [7, 1, 1], [87]],
    89 => ["work_package", [7, 1, 2], [88]],
    90 => ["work_package", [7, 2, 1], [88, 89]],
    93 => ["tracking", [7, 0, 0], []],
    138 => ["tracking", [8, 0, 0], []]
  }.freeze

  Result = Data.define(:number, :action, :detail)

  def initialize(apply:)
    @apply = apply
    @results = []
  end

  def run
    owner, name = REPO.split("/", 2)
    CARDS.each do |number, (kind, order, deps)|
      backfill_one(number, kind, order, deps, owner: owner, name: name)
    rescue StandardError => e
      @results << Result.new(number, "failed", "#{e.class}: #{e.message}")
    end

    failed = @results.select { |r| r.action == "failed" }
    puts JSON.pretty_generate({
      "ok" => failed.empty?,
      "apply" => @apply,
      "scanned" => @results.length,
      "backfilled" => @results.select { |r| r.action == "backfilled" }.map(&:number),
      "unchanged" => @results.select { |r| r.action == "unchanged" }.map(&:number),
      "failed" => failed.map { |r| {"issue" => r.number, "detail" => r.detail} }
    })
    failed.empty? ? 0 : 1
  end

  private

  def backfill_one(number, kind, order, deps, owner:, name:)
    raw = gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"])
    body = raw["body"].to_s
    block = extract_automation(body)

    if block && !block.key?("depends_on") && !block.key?("kind")
      # 已是新形态：order/external/kind label 全部校验后才算 unchanged
      # （#343 review：只对 order 会漏掉缺 kind label 的期父卡与非空 external 残留）。
      unless block["order"] == order
        raise "已迁移卡 order 与目标不一致：##{number} 现为 #{block["order"].inspect}，目标 #{order.inspect}"
      end
      if Array(block["external"]).any?
        raise "已迁移卡仍含非空 external：##{number} #{block["external"].inspect}（#332 起字段退场）"
      end
      verify_kind_label(number, kind, owner: owner, name: name)
      verify_edges(number, deps, owner: owner, name: name)
      @results << Result.new(number, "unchanged", "已是新形态，kind label 与边均一致")
      return
    end

    # 旧形态（无 Automation 或残留旧字段）：构建目标块。
    # external 不再写入（#332：字段随 #70 迁移退场）。
    new_block = { "schema" => 1, "order" => order, "external" => [] }
    new_body = if block
      replace_automation_block(body, new_block) ||
        raise("automation 块替换失败：##{number}")
    else
      # 无 Automation 的卡：追加在正文末尾（保留原文不动）。
      "#{body.rstrip}\n\n## Automation\n\n```json automation\n#{JSON.pretty_generate(new_block)}\n```\n"
    end

    if @apply
      add_kind_label(number, kind, owner: owner, name: name) unless kind == "work_package"
      write_edges(number, deps, owner: owner, name: name)
      update_body(number, new_body, new_block: new_block, owner: owner, name: name)
      verify_edges(number, deps, owner: owner, name: name)
    end
    @results << Result.new(number, "backfilled",
      "kind=#{kind} order=#{order.inspect} 边=#{deps.inspect}")
  end

  # --- GitHub 访问（写段后一律回读，不一致即抛错） ---

  def gh(args)
    out, status = Open3.capture2e("gh", *args)
    raise "gh 失败：gh #{args.join(' ')}：#{out[0, 200]}" unless status.success?

    out
  end

  def gh_json(args)
    JSON.parse(gh(args))
  end

  # 缺块返回 nil；有块但 JSON 非法抛错——两者语义不同：非法块走「无块」分支
  # 会先写边再追加第二块，且重跑永远无法恢复（#343 review）。
  def extract_automation(body)
    match = normalize_body(body).match(/^```json[ \t]+automation[ \t]*\n(.*?)^```[ \t]*$/m)
    return nil unless match

    JSON.parse(match[1])
  rescue JSON::ParserError
    raise "automation 块存在但 JSON 非法：须人工修复后再回填"
  end

  # Windows 正文（CRLF）会同时骗过缺块判定与替换回读（#343 review 二轮）：
  # 与公共 JsonBlock 同口径，先归一换行再匹配。
  def normalize_body(body)
    body.to_s.gsub("\r\n", "\n").gsub("\r", "\n")
  end

  def replace_automation_block(body, new_block)
    regenerated = JSON.pretty_generate(new_block)
    count = 0
    out = normalize_body(body).gsub(/^```json[ \t]+automation[ \t]*\n(.*?)^```[ \t]*$/m) do
      count += 1
      "```json automation\n#{regenerated}\n```"
    end
    count == 1 ? out : nil
  end

  # 仓库标签分页收齐（默认每页 30，kind:* 在后续页会被误判缺失而重复创建）。
  def all_repo_labels(owner, name)
    labels = []
    page = 1
    loop do
      batch = gh_json(["api", "repos/#{owner}/#{name}/labels?per_page=100&page=#{page}"])
      raise "labels 返回非数组" unless batch.is_a?(Array)

      labels.concat(batch.map { |item| item["name"] })
      break if batch.length < 100

      page += 1
    end
    labels
  end

  def issue_database_id(number, owner:, name:)
    gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"]).fetch("id")
  end

  # 写边走专用端点（PATCH 改 blocked_by 会被静默忽略），写后回读。
  def write_edges(number, deps, owner:, name:)
    current = read_edges(number, owner: owner, name: name)
    deps.each do |dep|
      next if current.include?(dep)

      gh(["api", "--method", "POST",
          "repos/#{owner}/#{name}/issues/#{number}/dependencies/blocked_by",
          "-F", "issue_id=#{issue_database_id(dep, owner: owner, name: name)}"])
    end
  end

  def read_edges(number, owner:, name:)
    items = []
    page = 1
    loop do
      batch = gh_json(["api",
        "repos/#{owner}/#{name}/issues/#{number}/dependencies/blocked_by?per_page=100&page=#{page}"])
      raise "blocked_by 返回非数组：##{number}" unless batch.is_a?(Array)

      items.concat(batch.map { |item| item.fetch("number") })
      break if batch.length < 100

      page += 1
    end
    items.sort
  end

  def verify_edges(number, deps, owner:, name:)
    after = read_edges(number, owner: owner, name: name)
    missing = deps - after
    raise "边回读缺失：##{number} 缺 #{missing.inspect}（实得 #{after.inspect}）" unless missing.empty?

    extra = after - deps
    raise "边回读多出：##{number} 多 #{extra.inspect}" unless extra.empty?
  end

  # kind label 终态校验：目标 label 恰在且无其他 kind label。
  def verify_kind_label(number, kind, owner:, name:)
    label = "kind:#{kind}"
    present = gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"])
      .fetch("labels").map { |item| item["name"] }.select { |item| item.start_with?("kind:") }
    if kind == "work_package"
      raise "work_package 卡不得带 kind label：##{number} 有 #{present.inspect}" unless present.empty?
    elsif present != [label]
      raise "kind label 不符：##{number} 现有 #{present.inspect}，目标 [#{label.inspect}]"
    end
  end

  def add_kind_label(number, kind, owner:, name:)
    label = "kind:#{kind}"
    existing = gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"])
      .fetch("labels").map { |item| item["name"] }.select { |item| item.start_with?("kind:") }
    raise "kind label 冲突：##{number} 已有 #{existing.inspect}，目标 #{label}" if existing.any? && !existing.include?(label)
    return if existing.include?(label)

    repo_labels = all_repo_labels(owner, name)
    unless repo_labels.any? { |item| item == label }
      gh(["api", "--method", "POST", "repos/#{owner}/#{name}/labels",
          "-f", "name=#{label}", "-f", "color=ededed", "-f", "description=工作包类型（#331）：#{kind}"])
    end
    gh(["api", "--method", "POST", "repos/#{owner}/#{name}/issues/#{number}/labels",
        "-f", "labels[]=#{label}"])
    after = gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"])
      .fetch("labels").map { |item| item["name"] }
    raise "kind label 回读缺失：##{number} 无 #{label}" unless after.include?(label)
  end

  def update_body(number, new_body, new_block:, owner:, name:)
    gh(["api", "--method", "PATCH", "repos/#{owner}/#{name}/issues/#{number}",
        "-f", "body=#{new_body}"])
    after = extract_automation(gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}"])["body"].to_s)
    raise "正文回读失败：##{number} automation 块缺失" unless after

    %w[depends_on kind].each do |key|
      raise "正文回读失败：##{number} 仍含 #{key}" if after.key?(key)
    end
    (after.keys | new_block.keys).each do |key|
      raise "正文回读失败：##{number} 的 #{key} 与目标不一致" unless after[key] == new_block[key]
    end
  end
end

exit(BackfillFutureMilestones.new(apply: ARGV.include?("--apply")).run)
