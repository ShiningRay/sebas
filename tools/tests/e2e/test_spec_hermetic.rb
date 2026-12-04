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
#   3. `spec/**/*.cr` 里的 URL 字面量主机必须落在白名单内（协议不限、大小写不敏感）；
#   4. `e2e/cases/**/*.cr` 必须能被 `crystal spec --dry-run` 编译。
#
# 例外分三类、每类只豁免一项检查：`# spec-external-ok:` 只放行 URL 主机、
# `# spec-transport-ok:` 只放行 LiveHttpTransport、`# spec-require-ok:` 只放行
# require e2e/；三类都必须写非空理由，检查会打印例外清单供 review 抽查。
#
# 第 4 条的准确口径：`--dry-run` 会编译整个工程、加载顶层代码（常量初始化会执行），
# 但**不执行任何 example**。所以 e2e 用例不得在文件顶层做网络请求或读凭据。
#
# 为了证明检查本身不是恒真，测试里还拿临时目录造了负向样本：命中
# `LiveHttpTransport.new`、外网 URL（含大写协议头）、空理由、以及「一类标注想顺带
# 豁免另一类」四种情形各要报错。没有这些，上面的断言只是「今天恰好没脏东西」。

require_relative "../support/boot"

module SpecHermetic
  # 允许出现在 spec 里的主机：本机回环、保留 TLD（RFC 2606）、以及 example.com。
  ALLOWED_EXACT_HOSTS = %w[127.0.0.1 ::1 localhost example.com].freeze
  ALLOWED_SUFFIXES = %w[.test .example .invalid].freeze

  # 例外标注分三类，**每类只豁免一项检查**（M6.9-WP2 #534 核验整改）：
  #   `# spec-external-ok: <理由>`  —— 只放行该文件的 URL 字面量主机；
  #   `# spec-transport-ok: <理由>` —— 只放行该文件里的 LiveHttpTransport（L3/L4 装置用）；
  #   `# spec-require-ok: <理由>`   —— 只放行该文件 require 到 e2e/。
  # 早期版本让三种共用一行标注，等于一行注释同时免掉三组断言——实测两个 L3/L4 装置
  # 文件就是靠这行过检的，契约「spec 不许 new LiveHttpTransport」形同虚设。
  # 三类都必须写非空理由，空理由本身就算违规（不允许「先加上再说」）。
  URL_EXCEPTION_MARKER = "# spec-external-ok:"
  TRANSPORT_EXCEPTION_MARKER = "# spec-transport-ok:"
  REQUIRE_EXCEPTION_MARKER = "# spec-require-ok:"
  EXCEPTION_MARKERS = [
    ["URL 主机", URL_EXCEPTION_MARKER],
    ["LiveHttpTransport", TRANSPORT_EXCEPTION_MARKER],
    ["require e2e", REQUIRE_EXCEPTION_MARKER],
  ].freeze

  # 协议不限（`https`/`wss`/`ftp` 都算），且大小写不敏感——`HTTPS://evil.com` 也是 URL。
  URL_LITERAL = %r!\b[a-z][a-z0-9+.\-]*://([^\s"'`)\]}>]+)!i.freeze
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

  # 标注行的理由：`nil` = 没有该标注；`""` = 有标注但没写理由（按违规处理）。
  #
  # 只认「行首（允许缩进）就是 marker」的整行注释——用 `include?` 会让字符串字面量里的
  # `"# spec-transport-ok: …"` 也当成标注，也会让某类理由里顺口提到的别类 marker 越权生效。
  def marker_reason(source, marker)
    line = source.lines.find { |candidate| candidate.lstrip.start_with?(marker) }
    return nil if line.nil?

    line.split(marker, 2).last.to_s.strip
  end

  # 空理由：三类标注都必须写理由，空理由本身就算违规。
  def blank_reason_offenders(root)
    spec_files(root).flat_map do |path|
      source = File.read(path, encoding: "UTF-8")
      relative = path.delete_prefix("#{root}/")
      EXCEPTION_MARKERS.filter_map do |_, marker|
        next unless marker_reason(source, marker) == ""

        "#{relative}: \"#{marker}\" 没写理由（例外必须说明为什么不该被拦）"
      end
    end
  end

  # 断言 1：不许在 spec 里直连真实服务（L3/L4 装置须显式写 `# spec-transport-ok:`）。
  def transport_offenders(root)
    spec_files(root).filter_map do |path|
      source = File.read(path, encoding: "UTF-8")
      next if marker_reason(source, TRANSPORT_EXCEPTION_MARKER)
      next unless source.include?(FORBIDDEN_TRANSPORT)

      "#{path.delete_prefix("#{root}/")}: 出现 #{FORBIDDEN_TRANSPORT}（进程内 spec 不许直连真实服务，" \
        "用录制回放或假传输；L3/L4 装置请写 \"#{TRANSPORT_EXCEPTION_MARKER} <理由>\"，URL 白名单仍独立生效）"
    end
  end

  # 断言 2：不许 require 到 e2e/（依赖方向只能 e2e → 公共代码）。
  def require_offenders(root)
    spec_files(root).filter_map do |path|
      source = File.read(path, encoding: "UTF-8")
      next if marker_reason(source, REQUIRE_EXCEPTION_MARKER)
      next unless source.match?(E2E_REQUIRE)

      "#{path.delete_prefix("#{root}/")}: require 指向 e2e/（依赖方向只能 e2e → 公共代码，spec 不许依赖 e2e）"
    end
  end

  # 断言 3：URL 字面量主机必须落在白名单内。
  def url_offenders(root)
    spec_files(root).flat_map do |path|
      source = File.read(path, encoding: "UTF-8")
      relative = path.delete_prefix("#{root}/")
      next [] if marker_reason(source, URL_EXCEPTION_MARKER)

      url_hosts(source).uniq.filter_map do |host|
        next if host_allowed?(host)

        "#{relative}: URL 主机 #{host} 不在白名单（#{ALLOWED_EXACT_HOSTS.join(', ')}、#{ALLOWED_SUFFIXES.join(', ')}）；" \
          "确有必要请在该文件写 \"#{URL_EXCEPTION_MARKER} <理由>\""
      end
    end
  end

  # 全部违规（空数组 = 通过）。
  def violations(root)
    blank_reason_offenders(root) + transport_offenders(root) + require_offenders(root) + url_offenders(root)
  end

  # 例外清单（供 review 抽查）：哪个文件用了哪类标注、理由是什么。
  def exceptions(root)
    EXCEPTION_MARKERS.flat_map do |label, marker|
      spec_files(root).filter_map do |path|
        reason = marker_reason(File.read(path, encoding: "UTF-8"), marker)
        next if reason.nil?

        "#{path.delete_prefix("#{root}/")} [#{label}]: #{reason.empty? ? '（未写理由）' : reason}"
      end
    end.sort
  end
end

class SpecHermeticTest < Minitest::Test
  ROOT = RepoPaths::ROOT

  def test_no_live_transport_in_specs
    offenders = SpecHermetic.transport_offenders(ROOT)

    assert_empty offenders,
                 "spec/ 里出现 #{SpecHermetic::FORBIDDEN_TRANSPORT}：进程内 spec 必须走录制回放或假传输；" \
                 "真实服务请用顶层 e2e/（见 e2e/README.md）"
  end

  def test_specs_do_not_require_e2e
    offenders = SpecHermetic.require_offenders(ROOT)

    assert_empty offenders,
                 "spec/ 里 require 了 e2e/：spec 必须能在没有任何 e2e 目录的环境里独立跑"
  end

  def test_spec_url_hosts_stay_in_allowlist
    found = SpecHermetic.url_offenders(ROOT)

    exceptions = SpecHermetic.exceptions(ROOT)
    unless exceptions.empty?
      puts "spec-hermetic: 已标注的例外 #{exceptions.size} 处："
      exceptions.each { |line| puts "  - #{line}" }
    end

    assert_empty found, "spec/ 的 URL 主机白名单违规：\n  - #{found.join("\n  - ")}"
  end

  # 空理由也算违规：三类标注都必须写清为什么不该被拦。
  def test_exception_markers_must_carry_a_reason
    assert_empty SpecHermetic.blank_reason_offenders(ROOT),
                 "有例外标注没写理由：\"# spec-xxx-ok:\" 后面必须跟一句为什么"
  end

  # 负向样本：检查器必须能红，且三类豁免必须互不覆盖。
  def test_detects_injected_violations
    Dir.mktmpdir("spec-hermetic") do |root|
      FileUtils.mkdir_p(File.join(root, "spec"))
      probe = File.join(root, "spec", "probe_spec.cr")

      File.write(probe, <<~CRYSTAL)
        require "../support/spec_helper"
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/calendar/v3/users/me/calendarList"
        other = "https://graph.microsoft.com/v1.0/me/events"
        local = "http://127.0.0.1:8080/ok"
        uppercase = "HTTPS://evil.example.org/x"
        replay = require "../e2e/support/e2e"
      CRYSTAL

      found = SpecHermetic.violations(root)
      joined = found.join("\n")

      assert_includes joined, SpecHermetic::FORBIDDEN_TRANSPORT, "应拦截 LiveHttpTransport.new"
      assert_includes joined, "require 指向 e2e/", "应拦截 require e2e/"
      assert_includes joined, "calendar.google.com", "应拦截外网 URL"
      assert_includes joined, "graph.microsoft.com", "应拦截第二个外网 URL"
      assert_includes joined, "evil.example.org", "大写协议头的 URL 也必须被拦（大小写不敏感）"
      refute_match(/URL 主机 127\.0\.0\.1/, joined, "回环地址不该被拦")

      # ① URL 标注只豁免主机，不豁免 transport/require。
      File.write(probe, <<~CRYSTAL)
        # spec-external-ok: 这里只做字符串解析，不发请求
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/placeholder"
        replay = require "../e2e/support/e2e"
      CRYSTAL

      still = SpecHermetic.violations(root).join("\n")
      refute_includes still, "calendar.google.com", "URL 标注应放行该文件的主机"
      assert_includes still, SpecHermetic::FORBIDDEN_TRANSPORT, "URL 标注不该顺带放行 transport"
      assert_includes still, "require 指向 e2e/", "URL 标注不该顺带放行 require"

      # ② transport 标注只豁免 transport；URL 仍要自己标注。
      File.write(probe, <<~CRYSTAL)
        # spec-transport-ok: L3 装置连本进程假服务
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/placeholder"
      CRYSTAL

      partial = SpecHermetic.violations(root).join("\n")
      refute_includes partial, SpecHermetic::FORBIDDEN_TRANSPORT, "transport 标注应放行 transport"
      assert_includes partial, "calendar.google.com", "transport 标注不该顺带放行 URL"

      # ③ 空理由算违规。
      File.write(probe, <<~CRYSTAL)
        # spec-require-ok:
        replay = require "../e2e/support/e2e"
      CRYSTAL

      blank = SpecHermetic.violations(root).join("\n")
      assert_includes blank, "没写理由", "空理由必须被拦"

      # ④ 三类标注齐全时全绿，且例外清单能逐条列出。
      File.write(probe, <<~CRYSTAL)
        # spec-external-ok: 只做字符串解析
        # spec-transport-ok: L3 装置连本进程假服务
        # spec-require-ok: 用例需要复用 e2e 的断言宏
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/placeholder"
        replay = require "../e2e/support/e2e"
      CRYSTAL

      assert_empty SpecHermetic.violations(root), "三类标注齐全后不该再有违规"
      assert_equal 3, SpecHermetic.exceptions(root).size, "例外清单应逐类列出三条"

      # ⑤ 标注必须是整行注释：字符串字面量里出现 marker 不算标注。
      File.write(probe, <<~CRYSTAL)
        transport = LiveHttpTransport.new
        note = "# spec-transport-ok: not a comment"
      CRYSTAL

      literal = SpecHermetic.violations(root).join("\n")
      assert_includes literal, SpecHermetic::FORBIDDEN_TRANSPORT,
                      "字符串字面量里的 marker 不该当成例外标注"

      # ⑥ 某类理由里提到别类 marker，不该让别类检查越权失效。
      File.write(probe, <<~CRYSTAL)
        # spec-transport-ok: 见 # spec-external-ok: 的说明
        transport = LiveHttpTransport.new
        url = "https://calendar.google.com/placeholder"
      CRYSTAL

      crossed = SpecHermetic.violations(root).join("\n")
      refute_includes crossed, SpecHermetic::FORBIDDEN_TRANSPORT, "transport 标注应放行 transport"
      assert_includes crossed, "calendar.google.com",
                      "理由里提到 URL marker 不该让 URL 检查失效（标注必须在行首）"
    end
  end

  # 第四组断言：e2e/cases 必须编译通过（编译并加载顶层代码——常量初始化会执行，
  # 但不执行任何 example；用例不得在顶层发请求或读凭据）。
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
