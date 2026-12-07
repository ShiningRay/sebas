require "spec"
require "../../../src/tools/web/ip_literal"

# IP 字面量分类用例（M7.6-WP1 #481）：SSRF 判定的地基，漏一类就是绕过。
#
# 与 transport_guard_spec 的分工：这里钉住「地址 -> 类别」的纯函数；
# 那边钉住「类别 -> 拒绝/放行」的决策路径。
describe Sebas::Tools::Web::IpLiteral do
  describe ".parse" do
    it "解析 IPv4 与 IPv6，等价写法归一到同一字节序列" do
      v4 = Sebas::Tools::Web::IpLiteral.parse("127.0.0.1") || raise "expected ip constant"
      v4.v4?.should be_true
      v4.bytes.should eq(Bytes[127, 0, 0, 1])

      short = Sebas::Tools::Web::IpLiteral.parse("::1") || raise "expected ip constant"
      long = Sebas::Tools::Web::IpLiteral.parse("0:0:0:0:0:0:0:1") || raise "expected ip constant"
      short.bytes.should eq(long.bytes)
      short.v4?.should be_false
    end

    it "IPv4-mapped IPv6 还原成 IPv4 字节" do
      mapped = Sebas::Tools::Web::IpLiteral.parse("::ffff:10.0.0.1") || raise "expected ip constant"
      mapped.v4?.should be_true
      mapped.bytes.should eq(Bytes[10, 0, 0, 1])
    end

    it "带 zone 的链路本地地址仍可解析" do
      Sebas::Tools::Web::IpLiteral.parse("fe80::1%eth0").should_not be_nil
    end

    it "非 IP 字符串返回 nil" do
      ["example.com", "", "999.1.1.1", "::zz"].each do |raw|
        Sebas::Tools::Web::IpLiteral.parse(raw).should be_nil, raw
      end
    end
  end

  describe ".private?" do
    it "IPv4 私网、环回、链路本地、CGNAT、保留与组播全部判私网" do
      ["10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.0.1",
       "127.0.0.1", "169.254.169.254", "169.254.1.1", "100.64.0.1",
       "192.0.0.1", "198.18.0.1", "224.0.0.1", "240.0.0.1", "255.255.255.255",
      ].each do |raw|
        addr = Sebas::Tools::Web::IpLiteral.parse(raw) || raise "expected ip constant"
        Sebas::Tools::Web::IpLiteral.private?(addr).should be_true, raw
      end
    end

    it "公网 IPv4 判公网（含 172.15 与 172.32 两个边界外样本）" do
      ["8.8.8.8", "1.1.1.1", "93.184.216.34", "172.15.0.1", "172.32.0.1",
       "100.63.255.255", "100.128.0.1",
      ].each do |raw|
        addr = Sebas::Tools::Web::IpLiteral.parse(raw) || raise "expected ip constant"
        Sebas::Tools::Web::IpLiteral.private?(addr).should be_false, raw
      end
    end

    it "IPv6 ULA、链路本地、环回、组播、NAT64 与元数据全部判私网" do
      ["::1", "::", "fc00::1", "fd00::1", "fd00:ec2::254", "fe80::1",
       "ff02::1", "64:ff9b::10.0.0.1",
      ].each do |raw|
        addr = Sebas::Tools::Web::IpLiteral.parse(raw) || raise "expected ip constant"
        Sebas::Tools::Web::IpLiteral.private?(addr).should be_true, raw
      end
    end

    it "公网 IPv6 判公网（含 fe80 同首字节的 fec0 与 2xxx 全局地址）" do
      ["2606:4700::1111", "2001:db8::1", "fec0::1"].each do |raw|
        addr = Sebas::Tools::Web::IpLiteral.parse(raw) || raise "expected ip constant"
        Sebas::Tools::Web::IpLiteral.private?(addr).should be_false, raw
      end
    end

    it "IPv4-mapped 地址按还原后的 IPv4 判定（不是按 v6 放行）" do
      mapped = Sebas::Tools::Web::IpLiteral.parse("::ffff:169.254.169.254") || raise "expected ip constant"
      Sebas::Tools::Web::IpLiteral.private?(mapped).should be_true

      public_mapped = Sebas::Tools::Web::IpLiteral.parse("::ffff:8.8.8.8") || raise "expected ip constant"
      Sebas::Tools::Web::IpLiteral.private?(public_mapped).should be_false
    end
  end
end
