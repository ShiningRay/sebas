# Telegram manager bot 探测（M10.2-WP6 #880；weixin-qqbot-telegram-channel-onboarding.md
# §3/§6.5）。配置期静态校验（Loader）只覆盖 token_ref/owner_user_id 与指针去重；
# 「token 是不是 manager」必须打真 API——getMe 返回的 `can_manage_bots` 只有真实
# manager bot 才为 true。本探测是 WP7 listener 接线与落地探测共用的单一入口：
# - ok(true)   —— token 有效且具备托管能力；
# - ok(false)  —— 明确失败原因（token 无效 / 无托管能力），调用方回执
#   「已保存、连接未验证」，不写账号；
# - 网络异常   —— 同 fail-closed，不猜测。
module Sebas
  module Channels
    module Telegram
      module ManagerProbe
        record Verdict, ok : Bool, error : String? do
          def ok? : Bool
            ok
          end
        end

        # 用 getMe 判 manager 资格：token 有效（ok=true）且 `can_manage_bots`。
        def self.verify(api : BotApi) : Verdict
          me = api.me
          return Verdict.new(false, "getMe failed: token invalid or network error") unless me
          if me["result"]?
            managed = me.dig?("result", "can_manage_bots").try(&.as_bool) || false
            managed ? Verdict.new(true, nil) : Verdict.new(false, "token valid but can_manage_bots is false (Bot Management Mode 未开启)")
          elsif me["can_manage_bots"]?
            # 替身/兼容形态：顶层字段直接可读（部分替身不包 result 壳）
            me["can_manage_bots"].as_bool ? Verdict.new(true, nil) : Verdict.new(false, "token valid but can_manage_bots is false (Bot Management Mode 未开启)")
          else
            Verdict.new(false, "getMe response missing can_manage_bots")
          end
        rescue ex : BotApiError
          Verdict.new(false, "getMe failed: #{ex.message}")
        end
      end
    end
  end
end
