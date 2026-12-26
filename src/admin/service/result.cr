require "json"

# 管理命令服务的统一结果（M9.1-WP1 #677，契约 web-agent-console.md §3.1）。
#
# 为什么需要它：同一命令要同时供 IPC（NDJSON 帧）与 HTTP（/api/v1）两个传输
# 使用。若两个传输各自渲染，形状就会漂移——验收要求「同一份 spec 断言两种
# 传输」，所以成败、状态码、载荷必须先收敛成一个值对象。
#
# 状态码只服务 HTTP；IPC 只用 ok? 与 payload/error 两个字段。组件未装配统一
# 501，与既有 HTTP 管理面口径一致（不静默返回空态）。
module Sebas
  module Admin
    module Service
      struct Result
        getter status : Int32
        getter payload : Hash(String, JSON::Any)?
        getter error : String?
        # 可选机器可读错误类别（M12.5-WP3 #1057）：IPC error 帧原样带出；
        # `ok=false` 与 `error` 文案保持兼容，HTTP 响应形状不变。
        getter code : String?

        def initialize(@status : Int32, @payload : Hash(String, JSON::Any)? = nil,
                       @error : String? = nil, @code : String? = nil)
        end

        def ok? : Bool
          @status >= 200 && @status < 300
        end

        def self.ok(payload : Hash(String, JSON::Any) = {} of String => JSON::Any,
                    status : Int32 = 200, code : String? = nil) : Result
          new(status, payload, nil, code)
        end

        # 组件未装配：命令存在但语义实现没接线，既不是 404 也不是空结果。
        def self.unavailable(message : String, code : String? = "unavailable") : Result
          new(501, nil, message, code)
        end

        # 入参校验失败（类型错、缺字段、非法枚举）：400。
        def self.invalid(message : String, code : String? = "invalid_request") : Result
          new(400, nil, message, code)
        end

        def self.failure(message : String, status : Int32 = 400, code : String? = nil) : Result
          new(status, nil, message, code)
        end
      end
    end
  end
end
