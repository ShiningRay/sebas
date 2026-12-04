# e2e 脱敏（M6.9-WP1 #533）
#
# 报告与日志里**不许**出现 token、完整邮箱、事件标题原文（提案 §7 硬约束）。
# 这里给三件工具：掩码、邮箱半遮、稳定短 id（用于在同一份报告内关联同一对象，
# 但不暴露原值）。不依赖外部库。
require "digest/sha256"

module E2E
  module Redact
    MASK = "***"

    # 任何可能带凭据的字符串 → 只剩长度提示。
    def self.secret(value : String?) : String
      return "(none)" if value.nil? || value.empty?

      "***#{value.bytesize}B"
    end

    # 邮箱：保留域名与首字符，local part 打码。`alice@example.com` → `a***@example.com`
    def self.email(value : String) : String
      at = value.index('@')
      return value if at.nil? || at.zero?

      "#{value[0]}***#{value[at..]}"
    end

    # 稳定短 id：只取 SHA-256 前 8 位十六进制。同一对象在同一份报告里可对齐，
    # 但无法反推原值。空值给固定占位。
    def self.id(value : String?) : String
      return "-" if value.nil? || value.empty?

      Digest::SHA256.hexdigest(value)[0, 8]
    end

    # 把一句话里的疑似 token/邮箱统一抹掉（用于把远端错误消息写进报告前）。
    EMAIL_PATTERN  = /[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}/
    SECRET_PATTERN = /(Bearer\s+|Basic\s+|token=)[A-Za-z0-9._\-+\/=]{8,}/i

    def self.scrub(text : String) : String
      scrubbed = text.gsub(EMAIL_PATTERN) { |match| email(match) }
      scrubbed.gsub(SECRET_PATTERN) { |match| "#{match.split(/[\s=]/, 2).first} #{MASK}" }
    end
  end
end
