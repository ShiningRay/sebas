# 渠道扫码 onboarding 的平台适配器契约（M8.7-WP2 #821）。
# 契约见 docs/design/proposals/channel-qr-onboarding.md §3.2：
#
#   每个平台实现三个纯 HTTP 动作，由状态机驱动；适配器不碰配置与 vault。
#
# 本文件只放抽象契约与轮询入参，平台实现见 feishu.cr / wecom.cr。
require "./state"

module Sebas
  module Platform
    module Onboarding
      # 一次 poll 的入参。`domain` 取自 attempt 的当前轮询域（飞书可能被
      # `tenant_brand` 切到 larksuite.com），`device_code` 由 begin 阶段持有。
      record PollState, domain : String, device_code : String

      # 平台适配器统一契约。
      abstract class Provider
        # 平台标识（写进账号配置的 `platform` 字段）：feishu.cn / larksuite.com。
        abstract def platform : String

        # 开始授权：拿验证 URL、过期时间与轮询间隔。
        abstract def begin_authorization(now : Int64) : BeginResult

        # 轮询一次。适配器不改 attempt 状态，只回 PollOutcome。
        abstract def poll(state : PollState) : PollOutcome

        # 授权成功后的凭据（形状由平台定，落地服务负责校验与写入）。
        abstract def credentials : Hash(String, String)
      end

      # 平台返回凭据但这些字段不可用：禁止「看起来成功」，按失败处理。
      class CredentialMissingError < Error
      end
    end
  end
end
