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

# scope 覆盖性校验（#381）复用调度器的两类条目匹配语义（目录前缀/文件精确），
# 同步复用门禁自己对「什么算测试文件」的判据（PathChecks::TOOLS_TEST_FILE），
# 不在此另写一份前缀逻辑或正则——两处各写一份正是 #384 首版误报的成因。
# 本脚本独立加载时 SebasAgents::InvalidPlan 可能未定义（policy/scope.rb 依赖它
# 上抛非法声明），此处补常量边界；两个被引文件都只用标准库，不引入 gem 依赖。
require_relative "agents/lib/sebas_agents/policy/scope"
require_relative "agents/lib/sebas_agents/path_checks"
module SebasAgents
  InvalidPlan = Class.new(StandardError) unless defined?(InvalidPlan)
end

class CheckCardMetadata
  REPO = ENV.fetch("SEBAS_REPO", "ShiningRay/sebas")
  LEGACY_KEYS = %w[depends_on kind].freeze
  MAX_DEPS_PER_CARD = 100

  def initialize(number)
    @number = number
    @problems = []
    @notes = [] # 非阻塞提示（scope 覆盖性建议），进输出不进退出码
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
      puts JSON.pretty_generate({"issue" => @number, "notes" => @notes, "ok" => @problems.empty?,
        "kind" => kind_labels, "problems" => @problems})
      return @problems.empty? ? 0 : 1
    end

    # 先按 kind 分流（#343 review 三轮）：tracking/manual/design 不进实现调度，
    # 不要求工作包 Automation；只有 work_package（零 kind label）才需要块。
    if kind_labels.any?
      check_kind(kind_labels, owner, name)
      puts JSON.pretty_generate({"issue" => @number, "notes" => @notes, "ok" => @problems.empty?,
        "kind" => kind_labels, "problems" => @problems})
      return @problems.empty? ? 0 : 1
    end

    block = extract_automation(@raw["body"].to_s)
    if block.nil?
      @problems << "缺 Automation 块（工作包必须携带 order/external 元数据）"
    else
      check_shape(block)
      # 覆盖性校验（#381 第 2 条）必须接在主入口上：只定义不调用等于死代码，
      # 建卡期拦不住「改 src/ 未声明 spec/」这类必然被 verify --pre 打回的配置。
      # 先过 legal_scope? 再调：normalize 对非法值上抛 InvalidPlan，而非法
      # scope 已由 check_shape 记为 problem——这里不能因同一处输入让脚本崩溃，
      # 否则一条问题卡会让整次自检变成异常栈而不是可读的问题清单。
      check_scope_coverage(block) if legal_scope?(block["scope"])
      check_kind(kind_labels, owner, name)
      check_edges(owner, name)
    end

    puts JSON.pretty_generate({
      "issue" => @number, "notes" => @notes,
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

  # scope 与门禁硬要求的覆盖性校验（#381 第 2 条）：建卡期拦截「改 src/ 未声明
  # spec/」「改 tools/ 代码未声明 tools/tests/」——这两类漏声明会在 verify
  # merge --pre 被 blocker 挡死且无豁免通道。
  #
  # 族判定用**探针路径**（样本路径机制）：对每个条目取 probe = 目录条目末尾补
  # x、文件条目取自身（均为可判定的具体路径），probe 的首路径段即条目族——
  # 子目录条目（spec/providers/）与单文件条目（spec/providers/x_spec.cr）都
  # 能落到 spec 族，不拿 spec/ 字面量比子目录条目。
  #
  # tools 测试用**门禁同一正则**（PathChecks::TOOLS_TEST_FILE）判定，不用单一样本
  # 路径：verify 认 tools/test_*.rb 与 tools/tests/<一层域>/test_*.rb 两种形态，
  # 只试根下 "tools/tests/x_test.rb" 会把合法的域目录声明（tools/tests/sebas_process/）
  # 误判成未覆盖（#390 实测：该卡仅因这条误报被判 ok=false）。
  # src→docs/ 为 must_fix 可由正文「无行为变更」豁免，故只提示不报错；单文件条目
  # 已支持精确匹配（#381 第 1 条），降级为建议提示。
  def check_scope_coverage(block)
    scope = SebasAgents::Policy::Scope.normalize(block["scope"])
    probes = scope.map { |entry| entry.end_with?("/") ? entry + "x" : entry }
    in_family = ->(probe, family) { probe.start_with?("#{family}/") }
    src_covered = probes.any? { |probe| in_family.call(probe, "src") }
    spec_covered = probes.any? { |probe| in_family.call(probe, "spec") }
    docs_covered = probes.any? { |probe| in_family.call(probe, "docs") }
    tools_code = probes.any? { |probe| in_family.call(probe, "tools") }
    if src_covered && !spec_covered
      @problems << "automation.scope 覆盖 src/ 但未覆盖 spec/：改 src/ 必须声明对应 spec/（verify merge --pre 硬要求）。" \
        "可粘贴：#{scope_suggestion(scope, "spec/")}"
    end
    if tools_code && !tools_tests_covered?(scope)
      @problems << "automation.scope 覆盖 tools/ 代码但未覆盖测试文件：改 tools/ 必须声明 tools/tests/（verify merge --pre 硬要求）。" \
        "可粘贴：#{scope_suggestion(scope, "tools/tests/")}"
    end
    if src_covered && !docs_covered
      @notes << "automation.scope 覆盖 src/ 但未覆盖 docs/：如 PR 无法声明「无行为变更」会被 must_fix 挡下。" \
        "可粘贴：#{scope_suggestion(scope, "docs/")}"
    end
    unless scope.all? { |entry| entry.end_with?("/") }
      @notes << "automation.scope 含单文件条目（#381 已支持文件精确匹配，建议改声明所在目录以纳入并行冲突预算粒度）"
    end
  end

  # 该 scope 是否覆盖门禁认可的测试文件形态。判据**完全复用门禁正则**
  # （PathChecks::TOOLS_TEST_FILE），不写死样本路径——#390 的首版实现只试
  # `tools/tests/x_test.rb`，把合法的域目录声明（tools/tests/sebas_process/）
  # 误判成未覆盖，属真实误报。
  #
  # 对目录条目，问题变成「该目录下是否存在任一能被正则接受的路径」。用几组
  # 补全试出答案，覆盖门禁认可的两种形态（legacy 根下、tools/tests/<一层域>/）
  # 与它们的共同祖先（tools/、tools/tests/）：
  def tools_tests_covered?(scope)
    scope.any? do |entry|
      if entry.end_with?("/")
        ["#{entry}test_x.rb", "#{entry}tests/domain/test_x.rb", "#{entry}domain/test_x.rb"]
          .any? { |probe| SebasAgents::PathChecks::TOOLS_TEST_FILE.match?(probe) }
      else
        SebasAgents::PathChecks::TOOLS_TEST_FILE.match?(entry)
      end
    end
  end

  # 缺失路径的**可粘贴建议**（#384 三轮改进）：只报错不给补法，建卡人还得自己
  # 摸索该写哪个前缀，同一处漏声明于是反复出现（#369/#370/#390 三次）。
  # 输出「当前 scope 追加一项」后的完整数组，复制即可粘回 Automation 块。
  # 追加项已存在（大小写/尾斜杠归一后相同）时不重复追加——建议里出现两项同义
  # 条目会让人以为要写两遍，也会让 scope 冲突预算变脏。
  def scope_suggestion(scope, extra)
    normalized = scope.map { |entry| entry.end_with?("/") ? entry : "#{entry}/" }
    added = normalized.include?(extra) ? scope : [*scope, extra]
    JSON.generate(added)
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

# 主入口守卫（accept-proposal 同款）：测试可 load 本文件测纯逻辑，不触发 GitHub 调用
if $PROGRAM_NAME == __FILE__
  abort "用法：ruby tools/check_card_metadata.rb <issue>" if ARGV.empty?
  exit(CheckCardMetadata.new(Integer(ARGV[0], 10)).run)
end
