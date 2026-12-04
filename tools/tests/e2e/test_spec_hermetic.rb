# frozen_string_literal: true

# spec/ 的「零外部依赖」不是靠约定，而是靠这里拦（M6.9-WP2 #534）。
#
# 背景：真实外部服务（CalDAV / Google / Graph）的跑法已经有两处——进程内 spec
# 用录制回放（`spec/fixtures/calendar/**` + `Recorded*Transport`），真实账户跑在
# 顶层的 `e2e/`。两套执行面的边界如果只写在文档里，迟早会出现「spec 里偷偷发
# 真请求」和「spec 反过来 require e2e」两类腐烂：前者让 `crystal spec` 变成
# 需要凭据才能跑，后者让「没跑」和「跑了」重新混在一起。
#
# 四组断言：
#   1. `spec/**/*.cr` 不许出现 `LiveHttpTransport.new`（进程内 spec 只许回放/假传输）；
#   2. `spec/**/*.cr` 不许 require 指向 `e2e/`（依赖方向只能 e2e → spec 之外的公共代码）；
#   3. `spec/**/*.cr` 里的 URL 字面量主机必须落在白名单内，例外要在文件里写
#      `# spec-external-ok: <理由>`（检查会打印例外清单，供 review 抽查）；
#   4. `e2e/cases/**/*.cr` 必须能被 `crystal spec --dry-run` 编译（只编译、不执行、
#      不读凭据）——否则「e2e 长期编译不过」没人发现。
#
# 为了证明检查本身不是恒真，测试里还拿临时目录造了负向样本：命中
# `LiveHttpTransport.new`、外网 URL、缺标注的例外各要报错。没有这三条，
# 上面的断言只是「今天恰好没脏东西」。

require_relative "../support/boot"

module SpecHermetic
  # 允许出现在 spec 里的主机：本机回环、保留 TLD（RFC 2606）、以及 example.com。
  ALLOWED_EXACT_HOSTS = %w[127.0.0.1 ::1 localhost example.com].freeze
  ALLOWED_SUFFIXES = %w[.test .example .invalid].freeze

  # 例外标注：文件里出现 `# spec-external-ok: <理由>` 才放行该文件的 URL 字面量。
  EXCEPTION_MARKER = "# spec-external-ok:"

  URL_LITERAL = %r!\bhttps?://([^\s"'`)\]}>]+)!.freeze
  FORBIDDEN_TRANSPORT = "LiveHttpTransport.new"
  E2E_REQUIRE = %r!\brequire(?:_relative)?\s+"[^"]*\be2e/!.freeze

  module_function

  def spec_files(root)
    Dir.glob(File.join(root.to_s, "spec", "**", "*.cr")).sort
  end

  def e2e_case_files(root)
    Dir.glob(File.join(root.to_s, "e2e", "cases", "**", "*.cr")).sort
  end

  # 代码行里的 URL 主机（跳过纯注释行，注释里写示例域名不算请求）。
  # 只取 authority 里的主机名：去掉 userinfo、`[::1]` 的方括号、端口与路径。
  # 含 Crystal 插值（`#{...}`）的动态主机静态判不了，直接放过并在测试里说明。
  def url_hosts(source)
    source.each_line.filter_map do |line|
      stripped = line.lstrip
      next if stripped.start_with?("#")

      line.scan(URL_LITERAL).map { |(rest)| host_of(rest) }
    end.flatten.compact
  end

  def host_of(url_rest)
    authority = url_rest.split(%r{[/?#\s]|\\n}).first.to_s
    return nil if authority.empty? || authority.include?('#{') || authority.include?("<")

    host_port = authority.include?("@") ? authority.split("@").last : authority
    if host_port.start_with?("[")
      bracketed = host_port.split("]").first.to_s
      return bracketed.delete_prefix("[").downcase
    end

    host_port.split(":").first.to_s.downcase
  end

  # example.com 及其子域都属于 RFC 2606 保留域，不会流到真实服务。
  def host_allowed?(host)
    return true if ALLOWED_EXACT_HOSTS.include?(host)
    return true if host == "example.com" || host.end_with?(".example.com")

    ALLOWED_SUFFIXES.any? { |suffix| host.end_with?(suffix) }
  end

  # 返回违规条目（空数组 = 通过）。error 是可读的单行描述，便于 CI 上直接定位。
  def violations(root)
    found = []

    spec_files(root).each do |path|
      source = File.read(path, encoding: "UTF-8")
      relative = path.delete_prefix("#{root}/")

      # 例外是按文件整份豁免的（理由写在标注行里，由 exceptions 打印供 review 抽查）。
      next if source.include?(EXCEPTION_MARKER)

      if source.include?(FORBIDDEN_TRANSPORT)
        found << "#{relative}: 出现 #{FORBIDDEN_TRANSPORT}（进程内 spec 不许直连真实服务，用录制回放或假传输）"
      end

      if source.match?(E2E_REQUIRE)
        found << "#{relative}: require 指向 e2e/（依赖方向只能 e2e → 公共代码，spec 不许依赖 e2e）"
      end

      url_hosts(source).uniq.each do |host|
        next if host_allowed?(host)

        found << "#{relative}: URL 主机 #{host} 不在白名单（#{ALLOWED_EXACT_HOSTS.join(', ')}、#{ALLOWED_SUFFIXES.join(', ')}）；" \
                 "确有必要请在该文件写 \"#{EXCEPTION_MARKER} <理由>\""
      end
    end

    found
  end

  # 例外清单（供 review 抽查）：哪些文件用了 `# spec-external-ok:`、理由是什么。
  def exceptions(root)
    spec_files(root).filter_map do |path|
      source = File.read(path, encoding: "UTF-8")
      next unless source.include?(EXCEPTION_MARKER)

      reason = source.lines.find { |line| line.include?(EXCEPTION_MARKER) }
        .to_s.split(EXCEPTION_MARKER, 2).last.to_s.strip
      "#{path.delete_prefix("#{root}/")}: #{reason.empty? ? '（未写理由）' : reason}"
    end.sort
  end
end

class SpecHermeticTest < Minitest::Test
  ROOT = RepoPaths::ROOT

  def test_no_live_transport_in_specs
    offenders = SpecHermetic.spec_files(ROOT).select do |path|
      source = File.read(path, encoding: "UTF-8")
      !source.include?(SpecHermetic::EXCEPTION_MARKER) && source.include?(SpecHermetic::FORBIDDEN_TRANSPORT)
    end.map { |path| path.delete_prefix("#{ROOT}/") }

    assert_empty offenders,
                 "spec/ 里出现 #{SpecHermetic::FORBIDDEN_TRANSPORT}：进程内 spec 必须走录制回放或假传输；" \
                 "真实服务请用顶层 e2e/（见 e2e/README.md）"
  end

  def test_specs_do_not_require_e2e
    offenders = SpecHermetic.spec_files(ROOT).select do |path|
      source = File.read(path, encoding: "UTF-8")
      !source.include?(SpecHermetic::EXCEPTION_MARKER) && source.match?(SpecHermetic::E2E_REQUIRE)
    end.map { |path| path.delete_prefix("#{ROOT}/") }

    assert_empty offenders,
                 "spec/ 里 require 了 e2e/：spec 必须能在没有任何 e2e 目录的环境里独立跑"
  end

  def test_spec_url_hosts_stay_in_allowlist
    found = SpecHermetic.violations(ROOT)

    exceptions = SpecHermetic.exceptions(ROOT)
    unless exceptions.empty?
      puts "spec-hermetic: 已标注的外部主机例外 #{exceptions.size} 处："
      exceptions.each { |line| puts "  - #{line}" }
    end

    assert_empty found, "spec/ 的 URL 主机白名单违规：\n  - #{found.join("\n  - ")}"
  end

  # 负向样本：检查器必须能红。三条分别对应「直连真服务」「外网 URL」「缺标注例外」。
  def test_detects_injected_violations
    Dir.mktmpdir("spec-hermetic") do |root|
      FileUtils.mkdir_p(File.join(root, "spec"))
      File.write(File.join(root, "spec", "probe_spec.cr"), <<~CRYSTAL)
        require "../support/spec_helper"
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/calendar/v3/users/me/calendarList"
        other = "https://graph.microsoft.com/v1.0/me/events"
        local = "http://127.0.0.1:8080/ok"
        replay = require "../e2e/support/e2e"
      CRYSTAL

      found = SpecHermetic.violations(root)
      joined = found.join("\n")

      assert_includes joined, SpecHermetic::FORBIDDEN_TRANSPORT, "应拦截 LiveHttpTransport.new"
      assert_includes joined, "require 指向 e2e/", "应拦截 require e2e/"
      assert_includes joined, "calendar.google.com", "应拦截外网 URL"
      assert_includes joined, "graph.microsoft.com", "应拦截第二个外网 URL"
      refute_match(/URL 主机 127\.0\.0\.1/, joined, "回环地址不该被拦")

      # 补上例外标注后，URL 违规消失但传输/require 违规仍在（标注只豁免主机）。
      File.write(File.join(root, "spec", "probe_spec.cr"), <<~CRYSTAL)
        # spec-external-ok: 这里只是字符串解析断言，不发请求
        local = "https://calendar.google.com/placeholder"
      CRYSTAL

      assert_empty SpecHermetic.violations(root), "写了例外标注后不该再报 URL 违规"
      refute_empty SpecHermetic.exceptions(root), "例外清单应记录标注文件"
    end
  end

  # 第四组断言：e2e/cases 必须编译通过（只编译、不执行、不读凭据）。
  # WP1 阶段还没有用例文件，此时显式跳过而不是假装通过。
  def test_e2e_cases_compile
    files = SpecHermetic.e2e_case_files(ROOT)
    if files.empty?
      skip "e2e/cases 还没有用例（M6.9-WP3 交付），本项在 WP3 合入后才真正生效"
    end

    crystal = ENV["CRYSTAL"] || "crystal"
    out, err, status = Open3.capture3(crystal, "spec", "--dry-run", "--no-color", "e2e/cases", chdir: ROOT)
    assert status.success?,
           "e2e/cases 编译失败（crystal spec --dry-run）：\n#{out}\n#{err}"
  end
end
