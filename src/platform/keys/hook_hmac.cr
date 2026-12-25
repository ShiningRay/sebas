require "openssl/hmac"
require "crypto/subtle"

# webhook per-hook HMAC-SHA256 验签原语（M12.2-WP2 #1027，契约
# webhook-ingress-security.md §4.3/§4.4）：
# - 签名串 = `<X-Sebas-Timestamp 文本> + "." + <原始请求体字节>`；
# - 头值 `sha256=<64 位小写 hex>`；时间戳仅 ASCII 十进制数字（无符号/空白）；
# - 时间窗双向、边界相等通过；统一 401 由 HTTP 层输出，reason 仅进审计；
# - 比较统一走 `Crypto::Subtle.constant_time_compare`，长度不等也不提前
#   短路（两侧补零到同一长度后比较，最后再核对长度相等）。
module Sebas
  module Platform
    module Keys
      module HookHmac
        extend self

        SIGNATURE_PREFIX  = "sha256="
        SIGNATURE_PATTERN = /\Asha256=[0-9a-f]{64}\z/
        TIMESTAMP_PATTERN = /\A[0-9]+\z/

        record Result, ok : Bool, reason : String? do
          def self.ok : Result
            new(true, nil)
          end

          def self.failure(reason : String) : Result
            new(false, reason)
          end

          def ok? : Bool
            @ok
          end
        end

        # 步骤 1（读体之前）：两个头存在且形态合法；签名头校验 64 位小写
        # hex，时间戳校验纯数字且可落入 Int64（避免超长数字拖到读体后）。
        def header_error(timestamp : String?, signature : String?) : String?
          return "invalid_timestamp" if timestamp.nil? || parse_timestamp(timestamp).nil?
          return "invalid_signature" if signature.nil? || !SIGNATURE_PATTERN.matches?(signature)
          nil
        end

        # ASCII 十进制 Unix 秒：不接受前导 +/-、空白、小数或非 ASCII 数字。
        def parse_timestamp(text : String) : Int64?
          return if text.empty? || !TIMESTAMP_PATTERN.matches?(text)
          text.to_i64?
        end

        # 过去/未来两个方向同窗；边界相等算通过。timestamp 非负，差值不会下溢。
        def within_window?(timestamp : Int64, now : Int64, tolerance_seconds : Int32) : Bool
          delta = timestamp >= now ? timestamp - now : now - timestamp
          delta <= tolerance_seconds.to_i64
        end

        # 签名串使用原始请求体字节，不做 JSON 解析/重序列化或字符串转码。
        def signature_for(secret : String, timestamp_text : String, body : String) : String
          timestamp_bytes = timestamp_text.to_slice
          body_bytes = body.to_slice
          payload = Bytes.new(timestamp_bytes.size + 1 + body_bytes.size)
          timestamp_bytes.copy_to(payload)
          payload[timestamp_bytes.size] = '.'.ord.to_u8
          body_bytes.copy_to(payload + timestamp_bytes.size + 1)
          digest = ::OpenSSL::HMAC.hexdigest(::OpenSSL::Algorithm::SHA256, secret, payload)
          "#{SIGNATURE_PREFIX}#{digest}"
        end

        # 对期望头值与提供头值做常量时间比较：先补零到同长再调用
        # Crypto::Subtle.constant_time_compare（不因长度不等提前返回），
        # 最后再判原始长度相等，避免短串补零误判相等。
        def compare_signatures(expected : String, provided : String) : Bool
          expected_bytes = expected.to_slice
          provided_bytes = provided.to_slice
          max_size = expected_bytes.size > provided_bytes.size ? expected_bytes.size : provided_bytes.size
          padded_expected = Bytes.new(max_size, 0_u8)
          padded_provided = Bytes.new(max_size, 0_u8)
          expected_bytes.copy_to(padded_expected)
          provided_bytes.copy_to(padded_provided)
          equal = ::Crypto::Subtle.constant_time_compare(padded_expected, padded_provided)
          equal && expected_bytes.size == provided_bytes.size
        end

        # 步骤 3（读体之后、admission 之前）：时间窗 → secret → 签名。
        # secret nil/空由调用方归类为 secret_unavailable（vault 缺失或读取失败）。
        def verify(secret : String?, timestamp_text : String, signature : String,
                   body : String, tolerance_seconds : Int32, now : Int64) : Result
          timestamp = parse_timestamp(timestamp_text)
          return Result.failure("invalid_timestamp") unless timestamp
          return Result.failure("timestamp_out_of_window") unless within_window?(timestamp, now, tolerance_seconds)
          return Result.failure("secret_unavailable") if secret.nil? || secret.empty?
          expected = signature_for(secret, timestamp_text, body)
          matches = compare_signatures(expected, signature)
          matches ? Result.ok : Result.failure("invalid_signature")
        end
      end
    end
  end
end
