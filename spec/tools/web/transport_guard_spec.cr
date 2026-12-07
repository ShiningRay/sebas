# spec-external-ok: 只在本机回环上建临时 TLS 桩服务，不发外网请求
require "spec"
require "http/server"
require "../../../src/tools/web/transport_guard"

# 传输守卫用例（M7.6-WP1 #481）：SSRF 判定的每一类地址、逐跳重定向、
# allowlist 与 blocked 的相对优先级，以及连接钉扎的真实行为。
#
# 判定用注入的解析器而不是真实 DNS：SSRF 用例必须能稳定表达「这个 host
# 解析到那个地址」，靠网络环境不可靠，也会让 CI 随 DNS 抖动。
describe Sebas::Tools::Web::TransportGuard do
  it "拒绝私网、环回、链路本地、ULA、元数据与 IPv4-mapped 地址" do
    [
      {"10.0.0.1", "IPv4 私网"},
      {"127.0.0.1", "环回"},
      {"172.16.5.4", "172.16/12"},
      {"192.168.1.1", "192.168/16"},
      {"169.254.169.254", "云元数据"},
      {"100.64.0.1", "CGNAT"},
      {"0.0.0.0", "未指定"},
      {"::1", "IPv6 环回"},
      {"fc00::1", "ULA"},
      {"fd00:ec2::254", "IPv6 元数据"},
      {"fe80::1", "链路本地"},
      {"::ffff:10.0.0.1", "IPv4-mapped 私网"},
      {"::ffff:169.254.169.254", "IPv4-mapped 元数据"},
      {"64:ff9b::10.0.0.1", "NAT64 映射私网"},
    ].each do |(address, label)|
      guard = Sebas::Tools::Web::TransportGuard.new(Sebas::Tools::Web::FetchConfig.new) do |_host, port|
        [Socket::IPAddress.new(address, port)]
      end

      error = begin
        guard.resolve("http://example.test/")
        nil
      rescue ex : Sebas::Tools::Web::GuardError
        ex
      end

      error.should_not be_nil
      error.as(::Sebas::Tools::Web::GuardError).reason.should eq("address_private"), "#{label} (#{address}) 应判为私网"
    end
  end

  it "任一解析答案命中私网即拒绝整个 host（不只看第一条）" do
    guard = Sebas::Tools::Web::TransportGuard.new(Sebas::Tools::Web::FetchConfig.new) do |_host, port|
      [Socket::IPAddress.new("93.184.216.34", port), Socket::IPAddress.new("127.0.0.1", port)]
    end

    error = begin
      guard.resolve("http://mixed.test/")
      nil
    rescue ex : Sebas::Tools::Web::GuardError
      ex
    end

    error.as(::Sebas::Tools::Web::GuardError).reason.should eq("address_private")
  end

  it "公网地址放行，且解析只发生一次" do
    calls = 0
    guard = Sebas::Tools::Web::TransportGuard.new(Sebas::Tools::Web::FetchConfig.new) do |_host, port|
      calls += 1
      [Socket::IPAddress.new("93.184.216.34", port)]
    end

    target = guard.resolve("https://example.test/path?q=1")
    target.host.should eq("example.test")
    target.path.should eq("/path?q=1")
    target.tls?.should be_true
    target.authority.should eq("example.test")
    target.addrs.map(&.address).should eq(["93.184.216.34"])
    calls.should eq(1)
  end

  it "allowed_hosts 精确命中时放行私网，但仍完成解析与地址校验" do
    seen = [] of String
    config = Sebas::Tools::Web::FetchConfig.from_yaml(%({"allowed_hosts": ["internal.test"]}))
    guard = Sebas::Tools::Web::TransportGuard.new(config) do |host, port|
      seen << host
      [Socket::IPAddress.new("10.1.2.3", port)]
    end

    target = guard.resolve("http://internal.test/health")
    target.allowed.should be_true
    target.addrs.first.address.should eq("10.1.2.3")
    seen.should eq(["internal.test"])
  end

  it "allowed_hosts 只对精确 host 生效，子域与相似域不继承放行" do
    config = Sebas::Tools::Web::FetchConfig.from_yaml(%({"allowed_hosts": ["internal.test"]}))
    guard = Sebas::Tools::Web::TransportGuard.new(config) do |_host, port|
      [Socket::IPAddress.new("10.1.2.3", port)]
    end

    ["http://sub.internal.test/", "http://internal.test.evil.test/"].each do |url|
      error = begin
        guard.resolve(url)
        nil
      rescue ex : Sebas::Tools::Web::GuardError
        ex
      end
      error.as(::Sebas::Tools::Web::GuardError).reason.should eq("address_private"), url
    end
  end

  it "blocked_hosts 先于 allowlist 生效，且不触发解析" do
    resolved = false
    config = Sebas::Tools::Web::FetchConfig.from_yaml(
      %({"allowed_hosts": ["x.test"], "blocked_hosts": ["x.test"]})
    )
    guard = Sebas::Tools::Web::TransportGuard.new(config) do |_host, port|
      resolved = true
      [Socket::IPAddress.new("10.0.0.1", port)]
    end

    error = begin
      guard.resolve("http://x.test/")
      nil
    rescue ex : Sebas::Tools::Web::GuardError
      ex
    end

    error.as(::Sebas::Tools::Web::GuardError).reason.should eq("host_blocked")
    resolved.should be_false
  end

  it "拒绝非 http(s)、userinfo 与缺 host 的 URL" do
    guard = Sebas::Tools::Web::TransportGuard.new(Sebas::Tools::Web::FetchConfig.new) do |_host, port|
      [Socket::IPAddress.new("93.184.216.34", port)]
    end

    {"file:///etc/passwd"             => "scheme_not_allowed",
     "ftp://example.test/x"           => "scheme_not_allowed",
     "http://user:pass@example.test/" => "userinfo_not_allowed",
    }.each do |url, reason|
      error = begin
        guard.resolve(url)
        nil
      rescue ex : Sebas::Tools::Web::GuardError
        ex
      end
      error.as(::Sebas::Tools::Web::GuardError).reason.should eq(reason), url
    end
  end

  it "重定向逐跳复检：跳数超限、降级到 http、跳出 allowlist 全部拒绝" do
    config = Sebas::Tools::Web::FetchConfig.from_yaml(
      %({"max_redirects": 1, "allowed_hosts": ["a.test"]})
    )
    guard = Sebas::Tools::Web::TransportGuard.new(config) do |host, port|
      address = host == "a.test" ? "10.0.0.1" : "10.0.0.2"
      [Socket::IPAddress.new(address, port)]
    end

    first = guard.resolve("https://a.test/start")
    second = guard.redirect!(first, "/next", 1)
    second.path.should eq("/next")
    second.host.should eq("a.test")

    {"跳数超限"         => -> { guard.redirect!(second, "/again", 2) },
     "https 降级"     => -> { guard.redirect!(first, "http://a.test/down", 1) },
     "越出 allowlist" => -> { guard.redirect!(first, "http://other.test/x", 1) },
    }.each do |label, action|
      error = begin
        action.call
        nil
      rescue ex : Sebas::Tools::Web::GuardError
        ex
      end
      error.should_not be_nil, label
    end

    downgrade = begin
      guard.redirect!(first, "http://a.test/down", 1)
      nil
    rescue ex : Sebas::Tools::Web::GuardError
      ex
    end
    (downgrade || raise "期望 scheme_downgrade").reason.should eq("scheme_downgrade")
  end

  it "连接只连已校验地址，不再发生第二次解析（钉扎）" do
    server = HTTP::Server.new do |context|
      context.response.content_type = "text/plain"
      context.response.print("pinned-ok")
    end
    address = server.bind_tcp("127.0.0.1", 0)
    spawn { server.listen }
    begin
      # 解析器故意返回一个与 host 名无关的本机端口，若实现退回让
      # HTTP::Client 自行解析，就一定连不上这个端口。
      config = Sebas::Tools::Web::FetchConfig.from_yaml(
        %({"allowed_hosts": ["pinned.test"]})
      )
      guard = Sebas::Tools::Web::TransportGuard.new(config) do |_host, _port|
        [Socket::IPAddress.new("127.0.0.1", address.port)]
      end

      target = guard.resolve("http://pinned.test/")
      io = guard.connect(target)
      begin
        client = HTTP::Client.new(io, target.host, target.port)
        response = client.get("/")
        response.status_code.should eq(200)
        response.body.should eq("pinned-ok")
      ensure
        io.close
      end
    ensure
      server.close
    end
  end
end
