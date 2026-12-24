require "digest/sha256"
require "json"
require "time"
require "../../tools/registry"

module Sebas
  module Mcp
    module Client
      # M12-WP2 #1017：有界内存调用记录（默认保留最近 1000 条）。只保存
      # 安全摘要（类别/字节数/digest/truncated），不含完整正文、token、env 或认证头。
      class CallRecord
        getter request_id : String
        getter server_id : String
        getter tool : String
        getter generation : Int64
        property status : String
        getter started_at : Time
        getter started_instant : Time::Instant
        property duration_ms : Int64 = 0_i64
        property error_code : String? = nil
        property category : String = "unknown"
        property bytes : Int64 = 0_i64
        property digest : String = ""
        property? truncated : Bool = false

        def initialize(@request_id : String, @server_id : String, @tool : String,
                       @generation : Int64, @started_at : Time = Time.utc)
          @started_instant = Time.instant
          @status = "connecting"
        end

        def elapsed_ms : Int64
          (Time.instant - @started_instant).total_milliseconds.to_i64
        end

        def summary_json : String
          {
            "category"  => category,
            "bytes"     => bytes,
            "digest"    => digest,
            "truncated" => truncated?,
          }.to_json
        end

        def to_h : Hash(String, JSON::Any)
          {
            "request_id"  => JSON::Any.new(request_id),
            "server_id"   => JSON::Any.new(server_id),
            "tool"        => JSON::Any.new(tool),
            "generation"  => JSON::Any.new(generation),
            "status"      => JSON::Any.new(status),
            "started_at"  => JSON::Any.new(started_at.to_rfc3339),
            "duration_ms" => JSON::Any.new(duration_ms),
            "error_code"  => JSON::Any.new(error_code),
            "summary"     => JSON::Any.new(summary_json),
          } of String => JSON::Any
        end
      end

      # 安全结果摘要：只从工具结果文本计算长度与 digest，不保存正文。
      module CallSummary
        extend self

        def apply(record : CallRecord, output : String, ok : Bool, truncated : Bool = false) : Nil
          record.category = ok ? "ok" : "error"
          record.bytes = output.bytesize.to_i64
          record.digest = output.empty? ? "" : Digest::SHA256.hexdigest(output)
          record.truncated = truncated
        end
      end
    end
  end
end
