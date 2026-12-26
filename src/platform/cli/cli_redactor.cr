require "json"

# CLI 调试输出脱敏（Proposal §7 / E8）：--verbose 打印帧往返前对敏感字段
# 递归打码；stdout 业务输出不经过本模块（响应 payload 原样输出）。
module Sebas
  module Platform
    module CLI
      module Redactor
        MASK = "[REDACTED]"

        SENSITIVE_EXACT_KEYS = Set{
          "token", "secret", "password", "passwd", "passphrase",
          "authorization", "api_key", "apikey", "private_key", "access_key",
          "credential", "credentials", "stdin_value", "cookie", "set-cookie",
          "client_secret", "refresh_token", "access_token", "id_token",
          "session_token", "bearer",
        }

        SENSITIVE_SUBSTRINGS = [
          "token", "secret", "password", "passwd", "passphrase",
          "authorization", "credential", "api_key", "apikey",
          "private_key", "access_key", "stdin_value",
        ]

        def self.sensitive_key?(key : String) : Bool
          normalized = key.downcase
          return true if SENSITIVE_EXACT_KEYS.includes?(normalized)
          SENSITIVE_SUBSTRINGS.any? { |part| normalized.includes?(part) }
        end

        def self.redact(value : JSON::Any) : JSON::Any
          case raw = value.raw
          when Hash
            result = {} of String => JSON::Any
            raw.each do |key, item|
              result[key] = sensitive_key?(key) ? JSON::Any.new(MASK) : redact(item)
            end
            JSON::Any.new(result)
          when Array
            JSON::Any.new(raw.map { |item| redact(item) })
          else
            value
          end
        end

        def self.redact(frame : Hash(String, JSON::Any)) : Hash(String, JSON::Any)
          result = {} of String => JSON::Any
          frame.each do |key, item|
            result[key] = sensitive_key?(key) ? JSON::Any.new(MASK) : redact(item)
          end
          result
        end

        def self.redact_line(line : String) : String
          parsed = begin
            JSON.parse(line)
          rescue JSON::ParseException
            return "[unparseable frame]"
          end
          redact(parsed).to_json
        end
      end
    end
  end
end
