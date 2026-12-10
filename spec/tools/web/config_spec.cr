# spec-external-ok: searx.local 与 10.0.0.9 是配置校验的样本值（含必须被拒的私网地址），不发请求
require "spec"
require "../../../src/tools/web/config"
require "../../../src/platform/config/loader"

# web 配置模型与校验用例（M7.6-WP1 #481；契约 web-search-fetch.md §7）。
#
# 校验是纯函数，因此绝大多数用例直接对值对象断言；只有「加载期拒绝并保留
# 旧配置」这一类必须走 Loader，因为它验的是接线而不是规则。
describe Sebas::Tools::Web::Config do
  it "缺省全关，且缺省值本身是合法配置" do
    config = Sebas::Tools::Web::Config.new
    config.search.enabled?.should be_false
    config.fetch.enabled?.should be_false
    config.validate.should be_empty
  end

  it "从 YAML 读到完整 web 段并保留各字段" do
    config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
      search:
        enabled: true
        searxng:
          base_url: http://127.0.0.1:8080
          timeout_ms: 3000
      fetch:
        enabled: true
        timeout_ms: 5000
        max_redirects: 2
        allowed_hosts: [internal.test]
        blocked_hosts: [bad.test]
      limits:
        max_concurrent: 2
      cache:
        enabled: false
        ttl_minutes: 5
      YAML

    config.search.enabled?.should be_true
    config.search.searxng.timeout_ms.should eq(3000)
    config.fetch.max_redirects.should eq(2)
    config.fetch.allowed_hosts.should eq(["internal.test"])
    config.limits.max_concurrent.should eq(2)
    config.cache.enabled?.should be_false
    config.validate.should be_empty
  end

  it "拒绝未知字段（strict），避免拼错的键被静默忽略" do
    expect_raises(YAML::ParseException) do
      Sebas::Tools::Web::Config.from_yaml("fetch:\n  max_redircts: 3\n")
    end
  end

  describe "搜索侧校验" do
    it "enabled 时 base_url 必填" do
      config = Sebas::Tools::Web::Config.from_yaml("search:\n  enabled: true\n")
      errors = config.validate
      errors.any?(&.includes?("web.search.searxng.base_url")).should be_true
    end

    it "关闭时不强制 base_url" do
      config = Sebas::Tools::Web::Config.from_yaml("search:\n  enabled: false\n")
      config.validate.should be_empty
    end

    it "base_url 必须是绝对 http(s)，且不含 userinfo/query/fragment" do
      {
        "searx.local:8080"            => "绝对",
        "http://user:pw@searx.local/" => "userinfo",
        "http://searx.local/?q=1"     => "query",
        "http://searx.local/#x"       => "fragment",
        "ftp://searx.local/"          => "绝对",
      }.each do |url, label|
        config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
          search:
            enabled: true
            searxng:
              base_url: #{url}
          YAML
        config.validate.should_not be_empty, "#{label}: #{url}"
      end
    end

    it "允许私网 base_url（运维自建 SearXNG 就在内网）" do
      config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
        search:
          enabled: true
          searxng:
            base_url: http://10.0.0.9:8080
        YAML
      config.validate.should be_empty
    end

    it "provider 只接受 searxng" do
      config = Sebas::Tools::Web::Config.from_yaml("search:\n  provider: google\n")
      config.validate.any?(&.includes?("web.search.provider")).should be_true
    end

    it "timeout_ms 有上下界" do
      [0, 99, 600_001].each do |value|
        config = Sebas::Tools::Web::Config.from_yaml("search:\n  searxng:\n    timeout_ms: #{value}\n")
        config.validate.any?(&.includes?("timeout_ms")).should be_true, value.to_s
      end
    end
  end

  describe "抓取侧校验" do
    it "各上限都在合理区间内，越界即报错" do
      {
        "max_response_bytes: 1023"     => "max_response_bytes",
        "max_response_bytes: 67108865" => "max_response_bytes",
        "max_chars: 0"                 => "max_chars",
        "max_redirects: 11"            => "max_redirects",
        "timeout_ms: 10"               => "timeout_ms",
      }.each do |line, field|
        config = Sebas::Tools::Web::Config.from_yaml("fetch:\n  #{line}\n")
        config.validate.any?(&.includes?(field)).should be_true, line
      end
    end

    it "max_redirects 允许 0（完全禁止跟随）" do
      config = Sebas::Tools::Web::Config.from_yaml("fetch:\n  max_redirects: 0\n")
      config.validate.should be_empty
    end

    it "user_agent 不能含控制字符（防头注入）" do
      config = Sebas::Tools::Web::Config.from_yaml(%(fetch:\n  user_agent: "Sebas\\r\\nX-Evil: 1"\n))
      config.validate.any?(&.includes?("user_agent")).should be_true
    end

    it "user_agent 不能为空" do
      config = Sebas::Tools::Web::Config.from_yaml(%(fetch:\n  user_agent: ""\n))
      config.validate.any?(&.includes?("user_agent")).should be_true
    end

    it "host 列表拒绝通配、后缀、大写与重复" do
      {
        "allowed_hosts: ['*.example.com']" => "通配",
        "allowed_hosts: ['.example.com']"  => "通配",
        "allowed_hosts: [Example.COM]"     => "小写",
        "allowed_hosts: [a.test, a.test]"  => "重复",
        "allowed_hosts: ['a b.test']"      => "非法",
      }.each do |line, label|
        config = Sebas::Tools::Web::Config.from_yaml("fetch:\n  #{line}\n")
        config.validate.should_not be_empty, label
      end
    end

    it "合法 host 列表通过校验" do
      config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
        fetch:
          allowed_hosts: [internal.test, 10.0.0.1, "::1"]
          blocked_hosts: [bad.test]
        YAML
      config.validate.should be_empty
    end
  end

  describe "limits 与 cache 校验" do
    it "max_concurrent 与 requests_per_minute 越界即报错" do
      {0 => "max_concurrent", 33 => "max_concurrent"}.each do |value, field|
        config = Sebas::Tools::Web::Config.from_yaml("limits:\n  max_concurrent: #{value}\n")
        config.validate.any?(&.includes?(field)).should be_true
      end

      config = Sebas::Tools::Web::Config.from_yaml("limits:\n  requests_per_minute: 601\n")
      config.validate.any?(&.includes?("requests_per_minute")).should be_true
    end

    it "cache 的 ttl/entries/bytes 都有上界" do
      config = Sebas::Tools::Web::Config.from_yaml(<<-YAML)
        cache:
          ttl_minutes: 0
          max_entries: 10001
          max_total_bytes: 1024
        YAML
      errors = config.validate
      errors.any?(&.includes?("ttl_minutes")).should be_true
      errors.any?(&.includes?("max_entries")).should be_true
      errors.any?(&.includes?("max_total_bytes")).should be_true
    end
  end

  describe "加载期接线" do
    it "非法 web 配置使 Loader 拒绝整份配置（保留旧配置由热更新层负责）" do
      raw = <<-YAML
        agents:
          main:
            model: test/model
        web:
          fetch:
            max_redirects: 99
        YAML

      expect_raises(Sebas::Platform::Config::ValidationError) do
        Sebas::Platform::Config::Loader.from_content(raw)
      end
    end

    it "顶层的 web 段被 Config 读到，缺省时回落全关" do
      raw = <<-YAML
        agents:
          main:
            model: test/model
        web:
          fetch:
            enabled: true
            allowed_hosts: [internal.test]
        YAML

      config = Sebas::Platform::Config::Loader.from_content(raw)
      config.web.fetch.enabled?.should be_true
      config.web.fetch.allowed_hosts.should eq(["internal.test"])

      bare = Sebas::Platform::Config::Loader.from_content(<<-YAML)
        agents:
          main:
            model: test/model
        YAML
      bare.web.fetch.enabled?.should be_false
    end
  end
end
