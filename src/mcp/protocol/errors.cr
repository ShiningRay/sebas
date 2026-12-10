require "json"

module Sebas
  module Mcp
    module Protocol
      # 协议层错误。`code` 是 JSON-RPC 错误码，`reason` 是稳定的机读标记，
      # 供上层把协议失败映射成工具调用结果（Proposal §8.3）。
      class Error < Exception
        getter code : Int32
        getter reason : String
        getter data : JSON::Any?

        def initialize(@code : Int32, message : String, @reason : String,
                       @data : JSON::Any? = nil)
          super(message)
        end

        def to_error_object : ErrorObject
          ErrorObject.new(code: @code, message: message.to_s, data: data)
        end
      end

      # JSON-RPC 2.0 标准错误码。
      module ErrorCode
        PARSE_ERROR      = -32700
        INVALID_REQUEST  = -32600
        METHOD_NOT_FOUND = -32601
        INVALID_PARAMS   = -32602
        INTERNAL_ERROR   = -32603
        # MCP 约定：资源不存在与请求取消各有固定码。
        RESOURCE_NOT_FOUND = -32002
        REQUEST_CANCELLED  = -32800
      end

      # 单条 JSON-RPC 错误对象。字段闭集：code / message / data。
      struct ErrorObject
        getter code : Int32
        getter message : String
        getter data : JSON::Any?

        def initialize(@code : Int32, @message : String, @data : JSON::Any? = nil)
        end

        def self.parse(raw : JSON::Any) : ErrorObject
          table = raw.as_h? || raise Protocol.invalid_request("error 必须是对象")
          unknown = table.keys - %w[code message data]
          unless unknown.empty?
            raise Protocol.invalid_request("error 含未知字段：#{unknown.join(",")}")
          end

          code = table["code"]?.try(&.as_i?)
          message = table["message"]?.try(&.as_s?)
          if code.nil? || message.nil?
            raise Protocol.invalid_request("error.code/message 缺失或类型错误")
          end

          new(code: code, message: message, data: table["data"]?)
        end

        def to_json_object : Hash(String, JSON::Any)
          object = {
            "code"    => JSON::Any.new(code.to_i64),
            "message" => JSON::Any.new(message),
          }
          data.try { |value| object["data"] = value }
          object
        end
      end

      def self.error(code : Int32, reason : String, message : String,
                     data : JSON::Any? = nil) : Error
        Error.new(code, message, reason, data)
      end

      def self.parse_error(detail : String) : Error
        error(ErrorCode::PARSE_ERROR, "parse_error", "Parse error: #{detail}")
      end

      def self.invalid_request(detail : String) : Error
        error(ErrorCode::INVALID_REQUEST, "invalid_request", "Invalid Request: #{detail}")
      end

      def self.invalid_params(detail : String) : Error
        error(ErrorCode::INVALID_PARAMS, "invalid_params", "Invalid params: #{detail}")
      end

      def self.method_not_found(method : String) : Error
        error(ErrorCode::METHOD_NOT_FOUND, "method_not_found", "Method not found: #{method}")
      end

      def self.unsupported_version(version : String) : Error
        data = JSON.parse({"reason"    => "unsupported_protocol_version",
                           "requested" => version}.to_json)
        error(ErrorCode::INVALID_REQUEST, "unsupported_protocol_version",
          "Unsupported protocol version: #{version}", data)
      end

      def self.limit_exceeded(kind : String, limit : Int64, actual : Int64) : Error
        data = JSON.parse({"reason" => "limit_exceeded", "kind" => kind,
                           "limit" => limit, "actual" => actual}.to_json)
        error(ErrorCode::INVALID_REQUEST, "limit_exceeded",
          "#{kind} 超限：#{actual} > #{limit}", data)
      end
    end
  end
end
