#!/usr/bin/env ruby
# frozen_string_literal: true

# 建卡/更新自检（#315 / WP #332）：验证一张卡的新形态元数据。
#
# 校验项（fail-closed，全部通过退出码 0）：
#   1. Automation 块存在且为新形态——无 depends_on / kind 残留；
#   2. order 为非负整数数组；
#   3. external 为空或缺省（#332 起字段退场，非空残留判非法）；
#   4. kind label 恰一个或零个（零 = work_package）；
#   5. Proposal / 人工卡分流——proposal 标签卡不得带 work_package Automation；
#   6. blocked_by 与正文「依赖卡：」声明双向回读一致（写边必须回读的落地检查）。
#
# 用法：ruby tools/check_card_metadata.rb <issue 编号>

require "json"
require "open3"

class CheckCardMetadata
  REPO = ENV.fetch("SEBAS_REPO", "ShiningRay/sebas")
  LEGACY_KEYS = %w[depends_on kind].freeze
  MAX_DEPS_PER_CARD = 100

  def initialize(number)
    @number = number
    @problems = []
    @raw = nil
  end

  def run
    owner, name = REPO.split("/", 2)
    @raw = gh_json(["api", "repos/#{owner}/#{name}/issues/#{@number}"])
    labels = @raw.fetch("labels").map { |item| item["name"] }
    kind_labels = labels.select { |item| item.start_with?("kind:") }

    # Proposal 分流前置（#343 review）：proposal 标签或原生 type=Proposal 任一命中
    # 即按 proposal 处理（与 Model::Issue#proposal? 同口径）；proposal 卡不得携带
    # work_package Automation，无 Automation 是合法形态。
    if labels.include?("proposal") || @raw.dig("type", "name").to_s.casecmp?("Proposal")
      block = extract_automation(@raw["body"].to_s)
      if block && !block.key?("kind")
        @problems << "proposal 卡不得携带 work_package Automation 块"
      elsif block && block["kind"] == "work_package"
        @problems << "proposal 卡不得携带 work_package Automation 块"
      end
      puts JSON.pretty_generate({"issue" => @number, "ok" => @problems.empty?,
        "kind" => kind_labels, "problems" => @problems})
      return @problems.empty? ? 0 : 1
    end

    # 先按 kind 分流（#343 review 三轮）：tracking/manual/design 不进实现调度，
    # 不要求工作包 Automation；只有 work_package（零 kind label）才需要块。
    if kind_labels.any?
      check_kind(kind_labels, owner, name)
      puts JSON.pretty_generate({"issue" => @number, "ok" => @problems.empty?,
        "kind" => kind_labels, "problems" => @problems})
      return @problems.empty? ? 0 : 1
    end

    block = extract_automation(@raw["body"].to_s)
    if block.nil?
      @problems << "缺 Automation 块（工作包必须携带 order/external 元数据）"
    else
      check_shape(block)
      check_kind(kind_labels, owner, name)
      check_edges(owner, name)
    end

    puts JSON.pretty_generate({
      "issue" => @number,
      "ok" => @problems.empty?,
      "kind" => kind_labels,
      "problems" => @problems
    })
    @problems.empty? ? 0 : 1
  end

  private

  def check_shape(block)
    LEGACY_KEYS.each do |key|
      @problems << "automation.#{key} 已废除（#331）" if block.key?(key)
    end
    order = block["order"]
    unless order.is_a?(Array) && order.all? { |part| part.is_a?(Integer) && part >= 0 }
      @problems << "automation.order 必须是非负整数数组"
    end
    external = block["external"]
    if !block.key?("external")
      # 缺省可接受（新卡可不写）；不报错。
    elsif !external.is_a?(Array)
      @problems << "automation.external 必须是数组"
    elsif external.any?
      @problems << "automation.external 已废除（#332）：真实前置写入原生 blocked_by"
    end
    @problems << "automation.scope 非法（如有必须是非空字符串数组且无 ..）" if block.key?("scope") && !legal_scope?(block["scope"])
  end

  def legal_scope?(values)
    values.is_a?(Array) && !values.empty? && values.all? do |value|
      value.is_a?(String) && !value.empty? && !value.include?("..") && !value.start_with?("/")
    end
  end

  def check_kind(kind_labels, owner, name)
    @problems << "kind label 必须恰一个，现有 #{kind_labels.sort.inspect}" if kind_labels.length > 1
    return unless kind_labels.length == 1

    label = kind_labels.first
    repo_labels = all_repo_labels(owner, name)
    @problems << "kind label #{label} 未在仓库 label 清单中定义" unless repo_labels.include?(label)
  end


  # 正文「依赖卡：」声明与原生 blocked_by 双向一致（写边回读的落地检查）。
  # 正文里没有依赖卡声明而原生有边 → 提示补正文；反之 → 提示补边。
  def check_edges(owner, name)
    native = read_edges(owner, name).sort
    @problems << "原生前置 #{native.length} 条超过上限 #{MAX_DEPS_PER_CARD}" if native.length > MAX_DEPS_PER_CARD

    # tracking/manual/design 卡不进实现调度：正文「依赖」节是背景引用，
    # 不做边对账（缺边/多边不算问题）。
    kinds = @raw.fetch("labels").map { |item| item["name"] }.select { |item| item.start_with?("kind:") }
    return if kinds.any?

    declared = dependency_section_numbers(@raw["body"].to_s)
    missing = declared - native
    @problems << "正文声明的依赖缺边：#{missing.inspect}（写边必须走专用端点并回读）" unless missing.empty?

    extra = native - declared
    @problems << "原生边未在正文声明：#{extra.inspect}（正文依赖卡：是边的人读事实源）" unless extra.empty?
  end

  # 正文「依赖」节内的 #N（人读事实源）。「依赖卡：」与「前置：」两种写法都认，
  # 节止于下一个同级或更高级标题；节外的编号不参与。
  def dependency_section_numbers(body)
    lines = body.gsub("\r\n", "\n").lines
    start = lines.index { |line| line.match?(/^#+\s*(前置依赖|依赖)\s*$/) }
    return [] unless start

    level = lines[start][/\A#+/].length
    section = []
    lines[(start + 1)..].to_a.each do |line|
      break if (m = line.match(/\A(#+)\s+\S/)) && m[1].length <= level

      section << line
    end
    section.join.scan(/(?:^|[^\w.])#(\d+)/).flatten.map(&:to_i).uniq.sort
  end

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

  def read_edges(owner, name)
    items = []
    page = 1
    loop do
      batch = gh_json(["api",
        "repos/#{owner}/#{name}/issues/#{@number}/dependencies/blocked_by?per_page=100&page=#{page}"])
      raise "blocked_by 返回非数组" unless batch.is_a?(Array)

      items.concat(batch.map { |item| item.fetch("number") })
      break if batch.length < 100

      page += 1
    end
    items
  end

  def extract_automation(body)
    body = normalize_body(body)
    matches = body.scan(/^```json[ \t]+automation[ \t]*\n(.*?)^```[ \t]*$/m)
    # 多块会让公共 JsonBlock.one 判结构非法（自检必须同口径，不能只看首块）。
    @problems << "automation 块多于一个（公共解析器会拒绝该卡）" if matches.length > 1
    return nil if matches.empty?

    JSON.parse(matches.first.first)
  rescue JSON::ParserError
    @problems << "automation 块存在但 JSON 非法：须人工修复（不能当缺块处理）"
    nil
  end

  # Windows 正文（CRLF）与公共 JsonBlock 同口径归一（#343 review 二轮）。
  def normalize_body(body)
    body.to_s.gsub("\r\n", "\n").gsub("\r", "\n")
  end

  def gh(args)
    out, status = Open3.capture2e("gh", *args)
    raise "gh 失败：gh #{args.join(' ')}：#{out[0, 200]}" unless status.success?

    out
  end

  def gh_json(args)
    JSON.parse(gh(args))
  end
end

abort "用法：ruby tools/check_card_metadata.rb <issue>" if ARGV.empty?
exit(CheckCardMetadata.new(Integer(ARGV[0], 10)).run)
