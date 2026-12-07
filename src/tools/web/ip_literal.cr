require "socket"

module Sebas
  module Tools
    module Web
      # IP 字面量解析与地址分类（M7.6-WP1 #481；契约 web-search-fetch.md §9.1）。
      #
      # 只用 stdlib 的 `Socket::IPAddress` 做规范化，**分类规则自己写**：
      # Crystal 的 `loopback?` 只覆盖 127/8 与 ::1，私网、链路本地、保留段、
      # 云元数据地址都判不出来，而这些正是 SSRF 的主战场。
      #
      # 统一口径：把 IPv4-mapped IPv6（`::ffff:a.b.c.d`）先还原成 IPv4 再判，
      # 否则 `::ffff:169.254.169.254` 会绕过 `169.254.0.0/16` 这条规则。
      module IpLiteral
        extend self

        # 规范化后的地址：v4 用 4 字节，v6 用 16 字节。用字节而非字符串比较，
        # 避免 `::1` 与 `0:0:0:0:0:0:0:1` 这类等价写法被判成不同值。
        record Addr, bytes : Bytes, v4 : Bool do
          getter? v4 : Bool

          def family : Socket::Family
            v4 ? Socket::Family::INET : Socket::Family::INET6
          end
        end

        # 解析失败返回 nil（调用方 fail-closed：判不出类别的地址一律拒绝）。
        def parse(raw : String) : Addr?
          text = raw.strip
          return if text.empty?
          # 去掉 IPv6 的 zone（fe80::1%eth0）：zone 不影响网段判定。
          text = text.split('%', 2).first

          ip = Socket::IPAddress.new(text, 0)
          bytes = to_bytes(ip)
          if bytes.size == 16 && v4_mapped?(bytes)
            return Addr.new(Bytes[bytes[12], bytes[13], bytes[14], bytes[15]], true)
          end
          Addr.new(bytes, bytes.size == 4)
        rescue Socket::Error
          nil
        end

        private def to_bytes(ip : Socket::IPAddress) : Bytes
          case ip.family
          when Socket::Family::INET
            v4_bytes(ip.address)
          else
            v6_bytes(ip.address)
          end
        end

        private def v4_bytes(text : String) : Bytes
          parts = text.split('.')
          raise Socket::Error.new("bad ipv4: #{text}") unless parts.size == 4

          Bytes.new(4) { |i| parts[i].to_u8 }
        end

        # Crystal 的 `address` 已把 v6 规范化成压缩形式；这里按
        # 「8 组 16 位 + 可选的尾部 IPv4」展开，遇到 `::` 补零。
        private def v6_bytes(text : String) : Bytes
          head, _, tail = text.partition("::")
          left = groups(head)
          right = groups(tail)

          if text.includes?("::")
            fill = 8 - left.size - right.size
            raise Socket::Error.new("bad ipv6: #{text}") if fill.negative?
            left.concat(Array(Int32).new(fill, 0))
            left.concat(right)
          else
            raise Socket::Error.new("bad ipv6: #{text}") unless left.size == 8
          end

          out = Bytes.new(16)
          left.each_with_index do |group, index|
            out[index * 2] = (group >> 8).to_u8!
            out[index * 2 + 1] = (group & 0xFF).to_u8!
          end
          out
        end

        private def groups(text : String) : Array(Int32)
          return [] of Int32 if text.empty?

          text.split(':').flat_map do |chunk|
            if chunk.includes?('.')
              v4_bytes(chunk).map(&.to_i)
                .each_slice(2).map { |(hi, lo)| (hi << 8) | lo }
            else
              [chunk.to_i(16)]
            end
          end
        end

        private def v4_mapped?(bytes : Bytes) : Bool
          return false unless bytes.size == 16
          10.times.all? { |i| bytes[i].zero? } && bytes[10] == 0xFF_u8 && bytes[11] == 0xFF_u8
        end

        # ---- 分类 ----

        # 私网 + 环回 + 链路本地 + 保留 + 云元数据 + 未指定：一律视为不可达。
        # 这是「默认拒绝」的判据集合，宁可多拒不可漏放。
        def private?(addr : Addr) : Bool
          addr.v4? ? private_v4?(addr.bytes) : private_v6?(addr.bytes)
        end

        # 表驱动而非逐条 if：网段清单是本模块最需要一眼读全、也最常增补的部分，
        # 判定复杂度不该随条目数线性上升（ameba 对逐条 if 的复杂度是硬拦）。
        UNADDRESSABLE_V4 = [
          {Bytes[0, 0, 0, 0], 8},      # 0.0.0.0/8 未指定
          {Bytes[10, 0, 0, 0], 8},     # 10.0.0.0/8
          {Bytes[127, 0, 0, 0], 8},    # 127.0.0.0/8 环回
          {Bytes[169, 254, 0, 0], 16}, # 169.254.0.0/16 链路本地（含云元数据 169.254.169.254）
          {Bytes[172, 16, 0, 0], 12},  # 172.16.0.0/12
          {Bytes[192, 168, 0, 0], 16}, # 192.168.0.0/16
          {Bytes[100, 64, 0, 0], 10},  # 100.64.0.0/10 CGNAT
          {Bytes[192, 0, 0, 0], 24},   # 192.0.0.0/24 IETF
          {Bytes[198, 18, 0, 0], 15},  # 198.18.0.0/15 基准测试
          {Bytes[224, 0, 0, 0], 3},    # 组播 224/4 + 保留 240/4 + 广播
        ]

        private def private_v4?(b : Bytes) : Bool
          UNADDRESSABLE_V4.any? { |(base, prefix)| in_prefix?(b, base, prefix) }
        end

        # 逐字节比较前缀：IPv4 只有 4 字节，比掩码运算更不容易写错。
        private def in_prefix?(bytes : Bytes, base : Bytes, prefix : Int32) : Bool
          full = prefix // 8
          return false unless bytes[0, full] == base[0, full]
          rest = prefix % 8
          return true if rest.zero?

          mask = (0xFF << (8 - rest)) & 0xFF
          (bytes[full] & mask) == (base[full] & mask)
        end

        private def private_v6?(b : Bytes) : Bool
          # ::/128 未指定、::1/128 环回
          return true if b[0..14].all?(&.zero?)
          # ULA fc00::/7
          return true if (b[0] & 0xFE_u8) == 0xFC_u8
          # 链路本地 fe80::/10
          return true if b[0] == 0xFE_u8 && (b[1] & 0xC0_u8) == 0x80_u8
          # 组播 ff00::/8
          return true if b[0] == 0xFF_u8
          # AWS/GCP/Azure 的 IPv6 元数据（fd00:ec2::254）已被 ULA 覆盖；
          # 这里再拦 64:ff9b::/96（NAT64）——它能映射到任意 IPv4，包括私网。
          return true if nat64?(b)

          false
        end

        private def nat64?(b : Bytes) : Bool
          b[0] == 0x00_u8 && b[1] == 0x64_u8 && b[2] == 0xFF_u8 && b[3] == 0x9B_u8 &&
            b[4..11].all?(&.zero?)
        end
      end
    end
  end
end
