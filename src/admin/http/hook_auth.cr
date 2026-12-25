# webhook per-hook 鉴权策略与验签结果值对象（M12.2-WP2 #1027，契约 §4.3/§4.7）。
# 策略由 gateway 每请求从当前已注册 workflow 取快照；HTTP 层只做传输与响应。
module Sebas
  module Admin
    module HTTP
      record HookPolicy,
        mode : String = "none",
        timestamp_tolerance_seconds : Int32 = 300,
        security_declared : Bool = false do
        def hmac? : Bool
          @mode == "hmac"
        end
      end

      # 验签结果：ok 决定 401；reason 只进审计日志，不进入 HTTP body。
      record HookAuthOutcome, ok : Bool, reason : String? = nil do
        def self.ok : HookAuthOutcome
          new(true, nil)
        end

        def self.failure(reason : String) : HookAuthOutcome
          new(false, reason)
        end

        def ok? : Bool
          @ok
        end
      end
    end
  end
end
