# 钉钉 owner 配对码（M10.3-WP4 #890；dingtalk-channel-onboarding.md §7.3、§10）。
#
# 纯函数：随机生成、归一化、显示分段、加盐 SHA-256 与常量时间比较。码本身只
# 出现在生成回执（终端/管理面展示）与进程内存；持久层只存盐与哈希，日志/Bus/
# 配置/回执文件一律不落码或哈希。
require "digest/sha256"
require "random/secure"

module Sebas
  module Channels
    module Dingtalk
      module PairingCode
        # 32 字符、每字符 5 bit（字节 & 31 均匀）：去掉了易混的 0/O/1/I。
        ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        LENGTH   = 8
        GROUP    = 4

        def self.generate : String
          bytes = Random::Secure.random_bytes(LENGTH)
          String.build(LENGTH) do |io|
            bytes.each { |byte| io << ALPHABET[byte & 31] }
          end
        end

        def self.salt : String
          Random::Secure.hex(16)
        end

        # 归一化整条消息：去空白/连字符、转大写；只接受恰好 LENGTH 位的码表字符。
        # 超长输入直接拒绝，避免对长文本做替换与哈希。
        def self.normalize(text : String) : String?
          return if text.bytesize > 64
          compact = String.build do |io|
            text.each_char do |char|
              next if char == '-' || char.whitespace?
              io << char.upcase
            end
          end
          return unless compact.size == LENGTH
          return unless compact.each_char.all? { |char| ALPHABET.includes?(char) }
          compact
        end

        def self.display(normalized : String) : String
          "#{normalized[0, GROUP]}-#{normalized[GROUP, LENGTH - GROUP]}"
        end

        def self.hash(salt : String, normalized : String) : String
          Digest::SHA256.hexdigest("#{salt}:#{normalized}")
        end

        def self.secure_compare(left : String, right : String) : Bool
          left_bytes = left.to_slice
          right_bytes = right.to_slice
          return false unless left_bytes.size == right_bytes.size
          diff = 0_u8
          left_bytes.each_with_index do |byte, index|
            diff |= byte ^ right_bytes[index]
          end
          diff == 0
        end
      end
    end
  end
end
