require "json"
require "./errors"

module Sebas
  module Mcp
    module Protocol
      # JSON-RPC 2.0 帧。字段闭集，未知字段一律拒绝：MCP 是外部输入边界，
      # 静默忽略未知字段会把「远端升级」变成不可见的语义漂移（Proposal §16-7）。
      module Frame
        MAX_FRAME_BYTES         =  1_048_576_i64
        DEFAULT_MAX_TOTAL_BYTES = 16_777_216_i64
        TOP_LEVEL_KEYS          = %w[jsonrpc id method params result error]
      end

      # 累计字节预算：单帧与整连接总量都设上限，超限即失败，不截断。
      class FrameBudget
        getter used : Int64

        def initialize(@max_total : Int64 = Frame::DEFAULT_MAX_TOTAL_BYTES,
                       @max_frame : Int64 = Frame::MAX_FRAME_BYTES)
          @used = 0_i64
        end

        def remaining : Int64
          @max_total - @used
        end

        def charge(bytes : Int64) : Nil
          if bytes > @max_frame
            raise Protocol.limit_exceeded("frame_bytes", @max_frame, bytes)
          end
          if @used + bytes > @max_total
            raise Protocol.limit_exceeded("total_bytes", @max_total, @used + bytes)
          end
          @used += bytes
        end
      end

      # 解析后的消息。请求/通知有 `method`，响应有 `result` 或 `error`。
      class Message
        enum Kind
          Request
          Notification
          Response
        end

        getter kind : Kind
        getter id : JSON::Any?
        getter method : String?
        getter params : JSON::Any?
        getter result : JSON::Any?
        getter error : ErrorObject?

        def initialize(@kind : Kind, @id : JSON::Any?, @method : String? = nil,
                       @params : JSON::Any? = nil, @result : JSON::Any? = nil,
                       @error : ErrorObject? = nil)
        end

        def request? : Bool
          @kind.request?
        end

        def notification? : Bool
          @kind.notification?
        end

        def response? : Bool
          @kind.response?
        end

        def id_number : Int64?
          @id.try(&.as_i64?)
        end

        def to_json_object : Hash(String, JSON::Any)
          object = {"jsonrpc" => JSON::Any.new("2.0")}
          case @kind
          when .request?, .notification?
            @id.try { |value| object["id"] = value }
            @method.try { |name| object["method"] = JSON::Any.new(name) }
            @params.try { |value| object["params"] = value }
          when .response?
            @id.try { |value| object["id"] = value }
            if error = @error
              object["error"] = JSON::Any.new(error.to_json_object.transform_values(&.as(JSON::Any)))
            else
              object["result"] = @result || JSON::Any.new(nil)
            end
          end
          object
        end
      end

      def self.parse_frame(text : String, budget : FrameBudget? = nil) : Message
        bytes = text.bytesize.to_i64
        budget.try(&.charge(bytes))

        raw = begin
          JSON.parse(text)
        rescue ex : JSON::ParseException
          raise Protocol.parse_error(ex.message.to_s)
        end

        table = raw.as_h? || raise Protocol.invalid_request("帧必须是 JSON 对象")
        unknown = table.keys - Frame::TOP_LEVEL_KEYS
        unless unknown.empty?
          raise Protocol.invalid_request("帧含未知字段：#{unknown.join(",")}")
        end

        unless table["jsonrpc"]?.try(&.as_s?) == "2.0"
          raise Protocol.invalid_request("jsonrpc 必须是 \"2.0\"")
        end

        params = table["params"]?
        if params
          unless params.as_h? || params.as_a?
            raise Protocol.invalid_request("params 必须是对象或数组")
          end
        end

        if table.has_key?("method")
          parse_call(table, params)
        else
          parse_response(table)
        end
      end

      private def self.parse_call(table : Hash(String, JSON::Any),
                                  params : JSON::Any?) : Message
        method = table["method"]?.try(&.as_s?)
        raise Protocol.invalid_request("method 必须是字符串") unless method

        if table.has_key?("result") || table.has_key?("error")
          raise Protocol.invalid_request("请求不能带 result/error")
        end

        if table.has_key?("id")
          id = table["id"]
          validate_id(id, allow_null: false)
          Message.new(Message::Kind::Request, id, method, params)
        else
          Message.new(Message::Kind::Notification, nil, method, params)
        end
      end

      private def self.parse_response(table : Hash(String, JSON::Any)) : Message
        if table.has_key?("params")
          raise Protocol.invalid_request("响应不能带 params")
        end

        has_result = table.has_key?("result")
        has_error = table.has_key?("error")
        if has_result == has_error
          raise Protocol.invalid_request("响应必须二选一：result 或 error")
        end

        id = table["id"]?
        validate_id(id, allow_null: has_error)

        error = has_error ? ErrorObject.parse(table["error"]) : nil
        Message.new(Message::Kind::Response, id, result: table["result"]?, error: error)
      end

      private def self.validate_id(id : JSON::Any?, allow_null : Bool) : Nil
        if id.nil?
          return if allow_null

          raise Protocol.invalid_request("缺少 id")
        end

        case id.raw
        when String, Int64
          # 合法
        when Nil
          unless allow_null
            raise Protocol.invalid_request("id 不能是 null")
          end
        else
          raise Protocol.invalid_request("id 必须是字符串或整数")
        end
      end
    end
  end
end
