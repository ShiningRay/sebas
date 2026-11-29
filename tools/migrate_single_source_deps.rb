#!/usr/bin/env ruby
# frozen_string_literal: true

# 单源依赖一次性迁移（#315 / WP #331）。
#
# 把 Automation 块迁移到 #331 后的新形态：
#   - 依赖唯一事实源 = GitHub 原生 blocked_by（automation.depends_on 删除）；
#   - kind 由互斥 label 表达（automation.kind 删除，非 work_package 补 label）；
#   - gate: 前置废除；external 数组保留（迁移期唯一声明）；scope/order 原样保留。
#
# 流程（fail-closed）：
#   1. 双读审计：逐卡比对 automation.depends_on 与原生 blocked_by；
#   2. 对齐的卡才迁移；分叉逐卡上报拒绝，不猜哪一边正确；
#   3. 单卡前置 > 100 拒绝；
#   4. 补 kind label 后回读；改正文后回读：旧字段消失、order/external/scope 原样。
#
# 用法：ruby tools/migrate_single_source_deps.rb [--apply]
#   缺省只读审计；--apply 才写。

require "json"

class MigrateSingleSourceDeps
  REPO = ENV.fetch("SEBAS_REPO", "ShiningRay/sebas")
  MAX_DEPS_PER_CARD = 100
  LEGACY_KEYS = %w[depends_on kind].freeze
  VALID_KINDS = %w[work_package design manual tracking].freeze

  Result = Data.define(:number, :state, :action, :detail)

  def initialize(apply:)
    @apply = apply
    @results = []
  end

  def run
    owner, name = REPO.split("/", 2)
    fetch_all_issues(owner, name).each { |raw| migrate_one(raw, owner: owner, name: name) }

    migrated = @results.select { |r| r.action == "migrated" }
    divergent = @results.select { |r| r.action == "divergent" }
    skipped = @results.count { |r| r.action == "skipped" }
    puts JSON.pretty_generate({
      "ok" => divergent.empty?,
      "apply" => @apply,
      "scanned" => @results.length,
      "migrated" => migrated.map(&:number),
      "divergent" => divergent.map { |r| {"issue" => r.number, "detail" => r.detail} },
      "skipped" => @results.count { |r| r.action == "skipped" }
    })
    divergent.empty? ? 0 : 1
  end

  private

  def migrate_one(raw, owner:, name:)
    number = raw.fetch("number")
    body = raw["body"].to_s
    block = extract_automation(body)
    unless block
      @results << Result.new(number, raw["state"], "skipped", "无 Automation 块")
      return
    end

    # 幂等：已迁移（无 depends_on/kind 且无 gate）的卡直接记 already，不再双读比对——
    # 已迁移块的 depends_on 缺失 ≠ 空依赖，误比会把单源卡判成与 blocked_by 分叉。
    if !block.key?("depends_on") && !block.key?("kind")
      @results << Result.new(number, raw["state"], "skipped", "已迁移（单源形态）")
      return
    end

    legacy_deps = Array(block["depends_on"]).map(&:to_i).sort
    native = fetch_blocked_by(number, owner: owner, name: name).sort
    unless legacy_deps.length <= MAX_DEPS_PER_CARD
      @results << Result.new(number, raw["state"], "divergent", "前置 #{legacy_deps.length} 条超过上限 #{MAX_DEPS_PER_CARD}")
      return
    end
    unless legacy_deps == native
      @results << Result.new(number, raw["state"], "divergent",
        "depends_on=#{legacy_deps.inspect} 与 blocked_by=#{native.inspect} 分叉，逐卡人工裁决")
      return
    end

    kind = block["kind"]
    unless VALID_KINDS.include?(kind.to_s)
      @results << Result.new(number, raw["state"], "divergent", "automation.kind 非法：#{kind.inspect}")
      return
    end

    new_block = block.reject { |key, _| LEGACY_KEYS.include?(key) }
    new_body = replace_automation_block(body, new_block)
    unless new_body
      @results << Result.new(number, raw["state"], "divergent", "automation 块替换失败（正文形态异常）")
      return
    end

    if @apply
      add_kind_label(number, kind, owner: owner, name: name) unless kind == "work_package"
      update_body(number, new_body, new_block: new_block, owner: owner, name: name)
    end
    @results << Result.new(number, raw["state"], "migrated",
      "依赖 #{legacy_deps.length} 条 → blocked_by 单源；kind=#{kind}" +
        (kind == "work_package" ? "（默认，免 label）" : "（补 kind label）"))
  end

  # --- GitHub 访问（gh CLI；写段后一律回读，不一致即抛错） ---

  def gh(args)
    require "open3"
    out, status = Open3.capture2e("gh", *args)
    raise "gh 失败：gh #{args.join(' ')}：#{out[0, 200]}" unless status.success?

    out
  end

  def gh_json(args)
    JSON.parse(gh(args))
  end

  def fetch_all_issues(owner, name)
    issues = []
    page = 1
    loop do
      batch = gh_json(["api", "repos/#{owner}/#{name}/issues?state=all&per_page=100&page=#{page}"])
      issues.concat(batch.reject { |item| item.key?("pull_request") })
      break if batch.length < 100

      page += 1
    end
    issues
  end

  def fetch_blocked_by(number, owner:, name:)
    gh_json(["api", "repos/#{owner}/#{name}/issues/#{number}/dependencies/blocked_by"])
      .map { |item| item.fetch("number") }
  rescue StandardError
    # 端点不可用/无数据：按空集处理。分叉审计据此判 depends_on 非空卡为分叉，
    # 不会把「读不到」当成「没有前置」（审计方向 fail-closed）。
    []
  end

  def extract_automation(body)
    match = body.match(/^```json automation[ \t]*\n(.*?)^```[ \t]*$/m)
    return nil unless match

    JSON.parse(match[1])
  rescue JSON::ParserError
    nil
  end

  def replace_automation_block(body, new_block)
    regenerated = JSON.pretty_generate(new_block)
    count = 0
    out = body.gsub(/^```json automation[ \t]*\n(.*?)^```[ \t]*$/m) do
      count += 1
      "```json automation\n#{regenerated}\n```"
    end
    count == 1 ? out : nil
  end

  def add_kind_label(number, kind, owner:, name:)
    label = "kind:#{kind}"
    labels_now = gh_json(["api", "repos/#{owner}/#{name}/labels"])
    unless labels_now.any? { |item| item["name"] == label }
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

    LEGACY_KEYS.each do |key|
      raise "正文回读失败：##{number} 仍含 #{key}" if after.key?(key)
    end
    (after.keys | new_block.keys).each do |key|
      raise "正文回读失败：##{number} 的 #{key} 与目标不一致" unless after[key] == new_block[key]
    end
  end
end

exit(MigrateSingleSourceDeps.new(apply: ARGV.include?("--apply")).run)
