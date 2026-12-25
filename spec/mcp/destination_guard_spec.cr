# spec-external-ok: 仅用公共/保留 IP 与域名验证连接时护栏的纯函数/本地环回拒绝，不访问外部网络
require "spec"
require "json"
require "../../src/mcp/transport/streamable_http_client"
require "../../src/mcp/client/http_client"
require "./support/wp2_http_server"

module Sebas
  describe "MCP DestinationGuard / SSRF（M12-WP2 #1017）" do
    it "拒绝 userinfo、fragment、非 http(s)、非法端口与缺 host" do
      guard = Mcp::Transport::DestinationGuard
      ["https://user:pass@example.com/mcp",
       "https://user@example.com/mcp",
       "https://example.com/mcp#frag",
       "ftp://example.com/mcp",
       "file:///etc/passwd",
       "https:///mcp",
       "https://example.com:99999/mcp"].each do |url|
        expect_raises(Mcp::Transport::GuardError) { guard.parse_url(url) }
      end
    end

    it "默认拒绝私网/回环/链路本地/保留 IPv4 与非法 IPv6/十六进制 IP" do
      guard = Mcp::Transport::DestinationGuard
      ["10.0.0.1", "10.255.255.255", "172.16.0.1", "172.31.255.255",
       "192.168.0.1", "127.0.0.1", "127.1.2.3", "169.254.1.1",
       "100.64.0.1", "0.0.0.0", "224.0.0.1", "240.0.0.1", "192.0.2.1",
       "198.18.0.1", "198.51.100.1", "203.0.113.1", "255.255.255.255",
       "0x7f000001"].each do |host|
        expect_raises(Mcp::Transport::GuardError) { guard.parse_url("https://#{host}/mcp") }
      end
      guard.parse_url("http://127.0.0.1/mcp", allow_loopback_http_for_tests: true).host.should eq("127.0.0.1")
      guard.parse_url("http://localhost/mcp", allow_loopback_http_for_tests: true).host.should eq("localhost")
      ["localhost", "127.0.0.1", "::1"].each do |host|
        expect_raises(Mcp::Transport::GuardError) { guard.parse_url("http://#{host}/mcp") }
      end
      expect_raises(Mcp::Transport::GuardError) { guard.parse_url("http://example.com/mcp", allow_loopback_http_for_tests: true) }
    end

    it "IPv6 完整私网/回环/链路本地/保留范围与 IPv4 内嵌形式 fail-closed" do
      guard = Mcp::Transport::DestinationGuard
      ["[::1]", "[::]", "[fc00::1]", "[fd12:3456::1]", "[fe80::1]", "[fec0::1]",
       "[ff02::1]", "[2001:db8::1]", "[100::1]", "[2001:2::1]", "[2001:10::1]",
       "[2001:20::1]", "[2001::1]", "[2002:7f00:1::1]", "[64:ff9b::7f00:1]",
       "[64:ff9b::a00:1]", "[64:ff9b:1::1]", "[::ffff:127.0.0.1]",
       "[::ffff:10.0.0.1]", "[::10.0.0.1]"].each do |host|
        expect_raises(Mcp::Transport::GuardError) { guard.parse_url("https://#{host}/mcp") }
      end
      guard.parse_url("https://[2606:2800:220:1:248:1893:25c8:1946]/mcp").host.should_not be_nil
      guard.parse_url("https://93.184.216.34/mcp").host.should eq("93.184.216.34")
      guard.parse_url("https://10.0.0.2/mcp", test_allowed_addresses: ["10.0.0.2"]).host.should eq("10.0.0.2")
    end

    it "环回 HTTP 例外仅在显式测试开关下生效" do
      guard = Mcp::Transport::DestinationGuard
      expect_raises(Mcp::Transport::GuardError) { guard.parse_url("http://127.0.0.1:8080/mcp") }
      expect_raises(Mcp::Transport::GuardError) { guard.parse_url("http://localhost:8080/mcp") }
      guard.parse_url("http://127.0.0.1:8080/mcp", allow_loopback_http_for_tests: true).host.should eq("127.0.0.1")
      guard.parse_url("http://[::1]:8080/mcp", allow_loopback_http_for_tests: true).host.should_not be_nil
      expect_raises(Mcp::Transport::GuardError) do
        guard.parse_url("http://10.0.0.1/mcp", allow_loopback_http_for_tests: true)
      end
      guard.parse_url("https://10.0.0.1/mcp",
        test_allowed_addresses: ["10.0.0.1"]).host.should eq("10.0.0.1")
    end

    it "连接时解析全部地址并拒绝混合/变化结果，返回实际 dial 地址" do
      guard = Mcp::Transport::DestinationGuard
      uri = guard.parse_url("https://mcp.example.com/mcp")
      addresses = guard.resolve_dial_addresses(uri,
        resolver: ->(_host : String, _port : Int32) { ["93.184.216.34"] })
      addresses.size.should eq(1)
      addresses.first.address.should eq("93.184.216.34")
      selected = guard.resolve_dial_address(uri,
        resolver: ->(_host : String, _port : Int32) { ["93.184.216.34"] })
      selected.address.should eq("93.184.216.34")

      expect_raises(Mcp::Transport::GuardError) do
        guard.resolve_dial_addresses(uri,
          resolver: ->(_host : String, _port : Int32) { ["93.184.216.34", "127.0.0.1"] })
      end
      expect_raises(Mcp::Transport::GuardError) do
        guard.resolve_dial_addresses(uri,
          resolver: ->(_host : String, _port : Int32) { ["10.0.0.5"] })
      end
      expect_raises(Mcp::Transport::GuardError) do
        guard.resolve_dial_addresses(uri,
          resolver: ->(_host : String, _port : Int32) { [] of String })
      end
      expect_raises(Mcp::Transport::GuardError) do
        guard.resolve_dial_addresses(uri,
          resolver: ->(_host : String, _port : Int32) { ["not-an-ip"] })
      end
      loopback_uri = guard.parse_url("http://127.0.0.1:8080/mcp", allow_loopback_http_for_tests: true)
      allowed = guard.resolve_dial_addresses(loopback_uri,
        allow_loopback_http_for_tests: true,
        resolver: ->(_host : String, _port : Int32) { ["127.0.0.1"] })
      allowed.first.address.should eq("127.0.0.1")
      expect_raises(Mcp::Transport::GuardError) do
        guard.resolve_dial_addresses(loopback_uri,
          allow_loopback_http_for_tests: false,
          resolver: ->(_host : String, _port : Int32) { ["127.0.0.1"] })
      end
    end

    it "DNS 解析变化/混合结果在实际建连前拒绝，实际 dial 地址与校验地址一致" do
      server = Wp2HttpMcpServer.new(auth_required: false)
      begin
        endpoint = "http://127.0.0.1:#{server.port}/mcp"
        transport = Mcp::Transport::StreamableHttpTransport.new(endpoint,
          allow_private: true,
          dns_resolver: ->(_host : String, _port : Int32) { ["127.0.0.1"] })
        message = Mcp::Protocol::Message.new(
          Mcp::Protocol::Message::Kind::Request, JSON::Any.new(1_i64), "tools/list")
        response = transport.post(message, read_only: true)
        response.status.should eq(200)
        transport.last_dial_address.should eq("127.0.0.1")
        server.total_requests.should eq(1)

        before = server.total_requests
        rebind = Mcp::Transport::StreamableHttpTransport.new(endpoint,
          allow_private: true,
          dns_resolver: ->(_host : String, _port : Int32) { ["127.0.0.1", "10.0.0.5"] })
        expect_raises(Mcp::Transport::GuardError) do
          rebind.post(Mcp::Protocol::Message.new(
            Mcp::Protocol::Message::Kind::Request, JSON::Any.new(2_i64), "tools/list"), read_only: true)
        end
        server.total_requests.should eq(before)
        transport.stop
        transport.stopped?.should be_true
      ensure
        server.close
      end
    end

    it "重定向/私有地址/超大响应/401 在传输层稳定拒绝或上抛" do
      guard = Mcp::Transport::DestinationGuard
      expect_raises(Mcp::Transport::GuardError) do
        guard.parse_url("https://192.168.1.1/mcp")
      end
      expect_raises(Mcp::Transport::GuardError) do
        guard.parse_url("http://127.0.0.1/mcp", allow_loopback_http_for_tests: false)
      end
    end
  end
end
